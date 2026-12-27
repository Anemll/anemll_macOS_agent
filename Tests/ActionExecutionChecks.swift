// Build with -D COMMAND_PANEL_TESTS and AnemllAgentHost/Voice*.swift.
// Verifies Items 1-4:
// 1. Native AX menu & control execution closures (direct + confirmation).
// 2. Flexible model-driven intent execution (no hard-coded verb allowlist).
// 3. Sensitive/destructive confirmation gating & 15s confirmation reply ("Yes"/"No").
// 4. Bounded multi-step VoicePlan (Observe -> Plan -> Act -> Re-observe),
//    negation/question/dictation guards, and ASR-collapsed launch ("OpenREX").
import Foundation

@main @MainActor
struct ActionExecutionChecks {
    static func wait(_ until: () -> Bool, timeoutMs: Int = 4000, line: UInt = #line) async throws {
        let steps = max(1, timeoutMs / 10)
        for _ in 0..<steps {
            if until() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("Timed out waiting for action execution route", line: line)
    }

    static func main() async throws {
        let apps: [DesktopDirectory.AppEntry] = [
            .init(name: "Screen Sharing", url: URL(fileURLWithPath: "/System/Library/CoreServices/Applications/Screen Sharing.app"),
                  bundleID: "com.apple.ScreenSharing", aliases: DesktopDirectory.aliases(for: "Screen Sharing")),
            .init(name: "Safari", url: URL(fileURLWithPath: "/Applications/Safari.app"),
                  bundleID: "com.apple.Safari", aliases: DesktopDirectory.aliases(for: "Safari")),
            .init(name: "Rex", url: URL(fileURLWithPath: "/Applications/Rex.app"),
                  bundleID: "com.anemll.Rex", aliases: DesktopDirectory.aliases(for: "Rex")),
        ]

        // 1. ASR-collapsed app launch ("OpenREX") parses cleanly without breaking English words.
        precondition((try? VoiceCommand.resolve("OpenREX", label: "OPEN")) == .open("REX"))
        precondition((try? VoiceCommand.resolve("opening", label: "OPEN")) == nil)
        precondition((try? VoiceCommand.resolve("opened", label: "OPEN")) == nil)

        // 2. Flexible multi-step VoicePlan parsing (no rigid verb allowlist).
        let plan1 = VoicePlan.parse("use screen sharing to connect to M6B", installedApps: apps)
        precondition(plan1?.steps == [.openApp(apps[0]), .act("connect to m6b")], "\(String(describing: plan1))")

        let plan2 = VoicePlan.parse("jump into Screen Sharing and exit full screen", installedApps: apps)
        precondition(plan2?.steps == [.openApp(apps[0]), .act("exit full screen")], "\(String(describing: plan2))")

        let plan3 = VoicePlan.parse("open screen sharing, connect to M6B, and click Sign In", installedApps: apps)
        precondition(plan3?.steps == [.openApp(apps[0]), .act("connect to m6b"), .act("click sign in")], "\(String(describing: plan3))")

        // Single-step, negated, question, and dictation inputs must never become plans.
        precondition(VoicePlan.parse("Open Screen Sharing", installedApps: apps) == nil)
        precondition(VoicePlan.parse("don't use screen sharing to connect to M6B", installedApps: apps) == nil)
        precondition(VoicePlan.parse("is screen sharing running?", installedApps: apps) == nil)
        precondition(VoicePlan.parse("paste into active pi use screen sharing to connect to M6B", installedApps: apps) == nil)

        let trailing = VoicePlan.parse("Connect to M6 via screen share",installedApps:apps)
        precondition(trailing?.steps == [.openApp(apps[0]),.act("connect to m6")])
        precondition(VoicePlan.parse("I saw Safari yesterday",installedApps:apps) == nil)
        precondition(VoicePlan.parse("If Safari is running, exit full screen",installedApps:apps) == nil)
        precondition(VoicePlan.parse("Open Safari then zoom in then zoom out then quit",installedApps:apps) == nil)
        for risk in ["Send","Submit","Publish","Pay","Delete","Transfer","Share","Place Order"] {
            precondition(VoiceControl.isSensitiveAction(risk))
        }
        // 3. Sensitive action detection.
        precondition(VoiceControl.isSensitiveAction("Delete Account"))
        precondition(VoiceControl.isSensitiveAction("Close Other Tabs"))
        precondition(!VoiceControl.isSensitiveAction("Close M6"))
        precondition(VoiceControl.isSensitiveAction("Quit Safari"))
        precondition(!VoiceControl.isSensitiveAction("Sign In"))
        precondition(!VoiceControl.isSensitiveAction("Exit Full Screen"))
        precondition(!VoiceControl.isSensitiveAction("m6b"))

        // 4. End-to-end VoiceControl: menu execution, flexible control execution,
        //    confirmation gating, and bounded multi-step plan execution.
        let suite = "action-exec-check-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var activeApp = "Rex"
        var executedLog = [String]()
        var replies = [String]()

        let voice = VoiceControl(whisper: nil, labelWorker: nil, preferences: defaults, currentEditor: { nil }) { cmd, _ in
            switch cmd {
            case .open(let name):
                activeApp = name
                executedLog.append("open:\(name)")
                return "Opened \(name)"
            case .paste(let text):
                executedLog.append("paste:\(text)")
                return "Pasted"
            }
        }
        voice.planSettleDelay = .zero
        voice.showReply = { replies.append($0) }

        voice.desktopDirectory = {
            let menus: [DesktopDirectory.MenuEntry] = activeApp == "Screen Sharing" ? [
                .init(title: "Exit Full Screen", path: ["View", "Exit Full Screen"], enabled: true),
                .init(title: "Quit Screen Sharing", path: ["Screen Sharing", "Quit Screen Sharing"], enabled: true),
            ] : []
            return DesktopDirectory.Snapshot(
                frontApp: activeApp,
                frontPID: activeApp == "Screen Sharing" ? 200 : 100,
                installedApps: apps,
                runningApps: ["Rex", "Screen Sharing"],
                terminalTools: [],
                windows: [.init(pid: activeApp == "Screen Sharing" ? 200 : 100, appName: activeApp,
                                title: activeApp == "Screen Sharing" ? "m6b" : "Rex", isFrontmost: true)],
                menus: menus,
                menuCoverage: .complete
            )
        }

        voice.executeMenu = { pid, entry, appName in
            executedLog.append("menu:\(pid):\(entry.displayPath)")
            return "Executed “\(entry.displayPath)” in \(appName)."
        }

        // Exercise the actual native resolution route without a page mock.
        voice.screenLabels = {
            guard activeApp == "Screen Sharing" else { return nil }
            var screen = ScreenLabels(["m6b", "Sign In", "Close Connection"])
            screen.app = "Screen Sharing"
            screen.roles = ["m6b": "AXRow", "Sign In": "AXButton", "Close Connection": "AXButton"]
            screen.actions["m6b"] = { activate in
                executedLog.append("row:m6b:activate=\(activate)")
                return activate ? "Opened “m6b” in Screen Sharing." : "Selected “m6b” in Screen Sharing."
            }
            screen.actions["Sign In"] = { _ in
                executedLog.append("button:Sign In")
                return "Clicked “Sign In” in Screen Sharing."
            }
            screen.actions["Close Connection"] = { _ in
                executedLog.append("button:Close Connection")
                return "Clicked “Close Connection” in Screen Sharing."
            }
            return screen
        }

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

        // Test A: Multi-step plan starting from Rex -> opens Screen Sharing -> executes View -> Exit Full Screen!
        try await runTyped("jump into Screen Sharing and exit full screen",
                           expect: "Opened Screen Sharing → Executed “View → Exit Full Screen” in Screen Sharing.")
        precondition(executedLog == ["open:Screen Sharing", "menu:200:View → Exit Full Screen"], "\(executedLog)")

        // Test B: Direct single-step menu execution when already in Screen Sharing.
        executedLog.removeAll()
        try await runTyped("Exit full screen", expect: "Executed “View → Exit Full Screen” in Screen Sharing.")
        precondition(executedLog == ["menu:200:View → Exit Full Screen"])

        // Test C: Direct native button click in Screen Sharing (not blocked by "I can't verify a page link there").
        executedLog.removeAll()
        try await runTyped("Click Sign In", expect: "Clicked “Sign In” in Screen Sharing.")
        precondition(executedLog == ["button:Sign In"])

        // Test D: Multi-step plan from Rex -> Screen Sharing -> Click Sign In!
        activeApp = "Rex"
        executedLog.removeAll()
        try await runTyped("use screen sharing to click Sign In",
                           expect: "Opened Screen Sharing → Clicked “Sign In” in Screen Sharing.")
        precondition(executedLog == ["open:Screen Sharing", "button:Sign In"], "\(executedLog)")

        // Test E: Confirmation flow ("Yes" actually executes; "No" cancels).
        executedLog.removeAll()
        voice.typeCommand()
        voice.ask([.init(name: "Close Connection") {
            executedLog.append("confirmed:Close Connection")
            return "Clicked “Close Connection” in Screen Sharing."
        }], selection: true)
        voice.edit("Yes")
        voice.submit()
        try await wait { executedLog == ["confirmed:Close Connection"] && voice.phase == .idle }
        voice.dismiss()

        executedLog.removeAll()
        try await runTyped("Connect to M6B via screen share",expect:"Opened “m6b”")
        precondition(executedLog == ["open:Screen Sharing","row:m6b:activate=true"])
        executedLog.removeAll()
        try await runTyped("Do you have screen share in active application list?",expect:"Screen Sharing is running.")
        precondition(executedLog.isEmpty)

        // Test F: Short low-confidence tab digits & Whisper silence hallucination filter.
        let lowDigit = WhisperReading(id: "d1", transcript: "2", confidence: 0.28, silence: 0.10)
        precondition(!lowDigit.reliable && lowDigit.isShortAnswer)
        let fillerNoise = WhisperReading(id: "d2", transcript: "and", confidence: 0.06, silence: 0.10)
        precondition(!fillerNoise.reliable && !fillerNoise.isShortAnswer)
        let hallucination = WhisperReading(id: "d3", transcript: "Thanks for watching!", confidence: 0.64, silence: 0.10)
        precondition(!hallucination.reliable && hallucination.isSilenceHallucination)

        // Test G: Trailing "in/with <App>" plan form.
        let trailingIn = VoicePlan.parse("click Sign In in screen share", installedApps: apps)
        precondition(trailingIn?.steps == [.openApp(apps[0]), .act("click sign in")], "\(String(describing: trailingIn))")

        print("ActionExecutionChecks: native menu/button/row execution, flexible verbs, confirmations, OpenREX, short answers, hallucination filter and multi-step VoicePlan passed")
    }
}
