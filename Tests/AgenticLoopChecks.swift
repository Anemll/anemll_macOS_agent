// Build with -D COMMAND_PANEL_TESTS and AnemllAgentHost/Voice*.swift.
// Verifies VoiceAgentLoop: JSON tool parsing (14 primitives), URL safety,
// destructive confirmation gating, silent ignore for non-commands, multi-step
// Observe -> Plan -> Act -> Re-observe loop, and end-to-end VoiceControl routing
// bypassing the legacy regex waterfall.
import AVFoundation
import CoreGraphics
import Foundation

@main @MainActor
struct AgenticLoopChecks {
    static func wait(_ until: () -> Bool, timeoutMs: Int = 4000, line: UInt = #line) async throws {
        let steps = max(1, timeoutMs / 10)
        for _ in 0..<steps {
            if until() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("Timed out waiting for agentic loop", line: line)
    }

    nonisolated static func envelope(_ content: String) -> Data {
        let obj: [String: Any] = ["choices": [["message": ["content": content]]]]
        return try! JSONSerialization.data(withJSONObject: obj)
    }

    static func main() async throws {
        // 1. Tool JSON parsing & URL safety checks.
        precondition(AgentToolCall.parse(raw: #"{"tool":"open_url","url":"youtube.com"}"#) == .openURL(url: "https://youtube.com"))
        precondition(AgentToolCall.parse(raw: "```json\n{\"tool\":\"open_url\",\"url\":\"https://www.youtube.com\"}\n```") == .openURL(url: "https://www.youtube.com"))
        precondition(AgentToolCall.parse(raw: #"{"tool":"open_url","url":"file:///etc/passwd"}"#) == nil)
        precondition(AgentToolCall.parse(raw: #"{"tool":"open_url","url":"javascript:alert(1)"}"#) == nil)
        precondition(AgentToolCall.parse(raw: #"{"tool":"switch_tab","index":2}"#) == .switchTab(index: 2))
        precondition(AgentToolCall.parse(raw: #"{"tool":"close_tab"}"#) == .closeTab)
        precondition(AgentToolCall.parse(raw: #"{"tool":"close_window","app":"Screen Sharing"}"#) == .closeWindow(app: "Screen Sharing"))
        precondition(AgentToolCall.parse(raw: #"{"tool":"quit_app","name":"Screen Sharing"}"#) == .quitApp(name: "Screen Sharing"))
        precondition(AgentToolCall.parse(raw: #"{"tool":"switch_space","direction":"main"}"#) == .switchSpace(direction: "main"))
        precondition(AgentToolCall.parse(raw: #"{"tool":"switch_space","direction":"left"}"#) == .switchSpace(direction: "left"))
        precondition(AgentToolCall.parse(raw: #"{"tool":"switch_space","direction":"right"}"#) == .switchSpace(direction: "right"))
        precondition(AgentToolCall.parse(raw: #"{"tool":"switch_space","direction":"mission_control"}"#) == .switchSpace(direction: "mission_control"))
        precondition(AgentToolCall.parse(raw: #"{"tool":"click","target":"Home"}"#) == .click(target: "Home", doubleClick: false, anchorID: nil, controlID: nil))
        precondition(AgentToolCall.parse(raw: #"{"tool":"click","target":"claude","anchor_id":14}"#) == .click(target: "claude", doubleClick: false, anchorID: 14, controlID: nil))
        precondition(AgentToolCall.parse(raw: #"{"tool":"click","target":"Remove","control_id":"c7"}"#) == .click(target: "Remove", doubleClick: false, anchorID: nil, controlID: "c7"))
        precondition(AgentToolCall.parse(raw: #"{"tool":"click","anchor_id":7}"#) == .click(target: "#7", doubleClick: false, anchorID: 7, controlID: nil))
        precondition(AgentToolCall.parse(raw: #"{"tool":"click","target":"m6b","double_click":true}"#) == .click(target: "m6b", doubleClick: true, anchorID: nil, controlID: nil))
        precondition(AgentToolCall.parse(raw: #"{"tool":"double_click","target":"m6b"}"#) == .click(target: "m6b", doubleClick: true, anchorID: nil, controlID: nil))
        let dupCtrl = AgentWorldSnapshot.ControlItem(id: "c2", label: "Remove", role: "AXButton", container: "table", pos: "bottom left", order: "2 of 3", x: 100, y: 200)
        precondition(dupCtrl.jeffDescription == "Remove (button) · table · bottom left · 2 of 3")
        let parsedExpect = AgentToolCall.parseStep(raw: #"{"tool":"double_click","target":"m6b","done":true,"expect":"dialog_or_change"}"#)
        precondition(parsedExpect?.done == true && parsedExpect?.expect == .dialogOrChange)
        let parsedGoalExpect = AgentToolCall.parseStep(raw: #"{"tool":"double_click","target":"m6b","done":true,"expect":{"kind":"title_contains","target":"m6b"}}"#)
        precondition(parsedGoalExpect?.expect == AgentExpectedOutcome(kind: .titleContains, target: "m6b"))
        let parsedDialogResolved = AgentToolCall.parseStep(raw: #"{"tool":"click","target":"Sign In","done":true,"expect":"dialog_resolved"}"#)
        precondition(parsedDialogResolved?.expect == .dialogResolved)
        precondition(AgentToolCall.parse(raw: #"{"tool":"type_text","text":"Nvidia","submit":true,"replace":true}"#) == .typeText(text: "Nvidia", submit: true, replace: true))
        precondition(AgentToolCall.parse(raw: #"{"tool":"clipboard_set","text":"hello"}"#) == .clipboardSet(text: "hello"))
        precondition(AgentToolCall.parse(raw: #"{"tool":"press_key","keys":["cmd","l"]}"#) == .pressKey(keys: ["cmd", "l"]))
        precondition(AgentToolCall.parse(raw: #"{"tool":"press_menu","path":["View","Exit Full Screen"]}"#) == .pressMenu(path: ["View", "Exit Full Screen"]))
        precondition(AgentToolCall.parse(raw: #"{"tool":"read_screen"}"#) == .readScreen)
        precondition(AgentToolCall.parse(raw: #"{"tool":"look_at_screen","query":"find macOS_agent claude"}"#) == .lookAtScreen(query: "find macOS_agent claude", region: "full"))
        precondition(AgentToolCall.parse(raw: #"{"tool":"look_at_screen","query":"find claude","region":"left"}"#) == .lookAtScreen(query: "find claude", region: "left"))
        precondition(AgentToolCall.parse(raw: #"{"tool":"ignore"}"#) == .ignore)

        // 1b. Visual grounding parser & privacy gate checks.
        let vf1 = AgentVisualFinding.parse(raw: #"{"found":true,"label":"macOS_agent (claude)","x_pct":10,"y_pct":55,"reason":"Left sidebar under agents."}"#)
        precondition(vf1?.found == true && vf1?.xPct == 10 && vf1?.yPct == 55 && vf1?.label == "macOS_agent (claude)")
        let vf2 = AgentVisualFinding.parse(raw: "```json\n{\"found\":true,\"x_pct\":120,\"y_pct\":-5,\"reason\":\"out of bounds\"}\n```")
        precondition(vf2?.found == true && vf2?.xPct == nil && vf2?.yPct == nil)
        precondition(!QwenPrivacy.allowsVisualCapture(app: "Safari", window: "YouTube", secureInput: true))
        precondition(!QwenPrivacy.allowsVisualCapture(app: "1Password", window: "Vault", secureInput: false))
        precondition(!QwenPrivacy.allowsVisualCapture(app: "Passwords", window: "All", secureInput: false))
        precondition(!QwenPrivacy.allowsVisualCapture(app: "Safari", window: "Private Browsing — Bank", secureInput: false))
        precondition(!QwenPrivacy.allowsVisualCapture(app: "Safari", window: "Checkout — Payment", secureInput: false))
        precondition(QwenPrivacy.allowsVisualCapture(app: "Rex", window: "M5.net: macOS_agent", secureInput: false))
        precondition(QwenPrivacy.allowsVisualCapture(app: "Screen Sharing", window: "m6b — Screen Sharing", secureInput: false))

        // 2. Destructive & consequential confirmation policy (code owns risk, not the model).
        precondition(AgentToolCall.pressMenu(path: ["File", "Close Other Tabs"]).requiresConfirmation(frontApp: "Safari"))
        precondition(AgentToolCall.pressMenu(path: ["Screen Sharing", "Quit Screen Sharing"]).requiresConfirmation(frontApp: "Screen Sharing"))
        precondition(!AgentToolCall.pressMenu(path: ["View", "Exit Full Screen"]).requiresConfirmation(frontApp: "Safari"))
        precondition(!AgentToolCall.closeWindow(app: "Screen Sharing").requiresConfirmation(frontApp: "Screen Sharing"))
        precondition(AgentToolCall.quitApp(name: "Screen Sharing").requiresConfirmation(frontApp: "Screen Sharing"))
        precondition(AgentToolCall.click(target: "Delete Account").requiresConfirmation(frontApp: "Safari"))
        precondition(!AgentToolCall.click(target: "Close Window").requiresConfirmation(frontApp: "Screen Sharing"))
        precondition(!AgentToolCall.click(target: "Search").requiresConfirmation(frontApp: "Safari"))
        precondition(AgentToolCall.pressKey(keys: ["cmd", "q"]).requiresConfirmation(frontApp: "Safari"))
        precondition(AgentToolCall.pressKey(keys: ["ctrl", "c"]).requiresConfirmation(frontApp: "Terminal"))
        precondition(AgentToolCall.pressKey(keys: ["return"]).requiresConfirmation(frontApp: "Terminal"))
        precondition(!AgentToolCall.pressKey(keys: ["return"]).requiresConfirmation(frontApp: "Safari"))
        precondition(!AgentToolCall.pressKey(keys: ["cmd", "l"]).requiresConfirmation(frontApp: "Safari"))
        precondition(!AgentToolCall.pressKey(keys: ["cmd", "["]).requiresConfirmation(frontApp: "Safari"))
        precondition(!AgentToolCall.pressKey(keys: ["ctrl", "tab"]).requiresConfirmation(frontApp: "Safari"))
        precondition(!AgentToolCall.pressKey(keys: ["ctrl", "left"]).requiresConfirmation(frontApp: "Safari"))
        precondition(!AgentToolCall.pressKey(keys: ["ctrl", "right"]).requiresConfirmation(frontApp: "Safari"))
        precondition(!AgentToolCall.switchSpace(direction: "main").requiresConfirmation(frontApp: "Screen Sharing"))
        precondition(AgentToolCall.typeText(text: "hi", submit: true).requiresConfirmation(frontApp: "Messages"))
        precondition(AgentToolCall.typeText(text: "rm -rf /", submit: true).requiresConfirmation(frontApp: "Terminal"))
        precondition(AgentToolCall.typeText(text: "echo hi\necho bye", submit: false).requiresConfirmation(frontApp: "Terminal"))
        precondition(AgentToolCall.typeText(text: "ls", submit: true).requiresConfirmation(frontApp: "Rex"))
        precondition(!AgentToolCall.typeText(text: "draft prompt", submit: false).requiresConfirmation(frontApp: "Rex"))
        precondition(!AgentToolCall.typeText(text: "Nvidia", submit: true).requiresConfirmation(frontApp: "Safari"))

        // 2b. Exact-match instant layer (<50ms, zero LLM call) & negation/multi-clause rejection.
        let browserSnap = AgentWorldSnapshot(
            frontApp: "Safari", appProfile: "browser", frontWindow: "YouTube",
            tabs: [.init(index: 1, title: "YouTube", active: true)],
            tabCoverage: "complete", axPartial: false, controls: [], menus: [],
            windows: [.init(app: "Mail", title: "Inbox", visibility: "another Space", freshness: "remembered", ageSeconds: 30, display: nil, rememberedTabs: nil)],
            runningApps: ["Safari", "Mail"], installedApps: [],
            frontPID: 123, frontWindowID: 456, sceneRevision: 7
        )
        precondition(VoiceAgentLoop.instantCommand("scroll down", snapshot: browserSnap) == .scroll(direction: "down", amount: "half"))
        precondition(VoiceAgentLoop.instantCommandBeforeObserve("scroll up") == .scroll(direction: "up", amount: "half"))
        precondition(VoiceAgentLoop.instantCommandBeforeObserve("scroll down half page") == .scroll(direction: "down", amount: "half"))
        precondition(VoiceAgentLoop.instantCommandBeforeObserve("page down") == .scroll(direction: "down", amount: "page"))
        precondition(VoiceAgentLoop.instantCommandBeforeObserve("scroll to bottom") == .scroll(direction: "down", amount: "bottom"))
        precondition(VoiceAgentLoop.instantCommandBeforeObserve("swipe right") == .switchSpace(direction: "right"))
        precondition(VoiceAgentLoop.instantCommandBeforeObserve("swipe right for next space") == .switchSpace(direction: "right"))
        precondition(VoiceAgentLoop.instantCommandBeforeObserve("swipe left") == .switchSpace(direction: "left"))
        precondition(VoiceAgentLoop.instantCommandBeforeObserve("swipe left for previous space") == .switchSpace(direction: "left"))
        precondition(VoiceAgentLoop.instantCommandBeforeObserve("go back to main desktop") == .switchSpace(direction: "main"))
        precondition(VoiceAgentLoop.instantCommandBeforeObserve("mission control") == .switchSpace(direction: "mission_control"))
        precondition(VoiceAgentLoop.instantCommandBeforeObserve("open Safari", resolveApp: { $0 == "safari" ? "Safari" : nil }) == .openApp(name: "Safari"))
        precondition(VoiceAgentLoop.instantCommandBeforeObserve("open X", resolveApp: { _ in nil }) == nil)
        precondition(VoiceAgentLoop.instantCommand("next tab", snapshot: browserSnap) == .pressKey(keys: ["ctrl", "tab"]))
        precondition(VoiceAgentLoop.instantCommand("go back", snapshot: browserSnap) == .pressKey(keys: ["cmd", "["]))
        precondition(VoiceAgentLoop.instantCommand("reload", snapshot: browserSnap) == .pressKey(keys: ["cmd", "r"]))
        precondition(VoiceAgentLoop.instantCommand("scroll down and click Home", snapshot: browserSnap) == nil)
        precondition(VoiceAgentLoop.instantCommand("don't scroll down", snapshot: browserSnap) == nil)
        precondition(VoiceAgentLoop.instantCommandBeforeObserve("you didn't scroll down") == nil)
        // 2c. Outcome verification checks (dialog override + unchanged window override).
        let beforeSnap = AgentWorldSnapshot(
            frontApp: "Screen Sharing", frontWindow: "Screen Sharing",
            environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
            tabs: [], controls: [.init(label: "m6b", role: "AXRow")],
            runningApps: ["Screen Sharing"], installedApps: [],
            frontPID: 42, frontWindowID: 100, sceneRevision: 10
        )
        var dialogSnap = beforeSnap
        dialogSnap.environment = .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true)
        dialogSnap.sceneRevision = 11
        let dialogCheck = VoiceAgentLoop.verifyOutcome(call: .click(target: "m6b", doubleClick: true), expect: .dialogOrChange, before: beforeSnap, after: dialogSnap)
        precondition(!dialogCheck.verified && (dialogCheck.note?.contains("dialog") == true))
        let noChangeCheck = VoiceAgentLoop.verifyOutcome(call: .click(target: "m6b", doubleClick: true), expect: .dialogOrChange, before: beforeSnap, after: beforeSnap)
        precondition(!noChangeCheck.verified)
        var connectedSnap = beforeSnap
        connectedSnap.frontWindow = "m6b — Screen Sharing"
        connectedSnap.sceneRevision = 12
        let okCheck = VoiceAgentLoop.verifyOutcome(call: .click(target: "m6b", doubleClick: true), expect: .dialogOrChange, before: beforeSnap, after: connectedSnap)
        precondition(okCheck.verified)
        let titleFail = VoiceAgentLoop.verifyOutcome(call: .click(target: "m6b", doubleClick: true), expect: .init(kind: .titleContains, target: "m6b"), before: beforeSnap, after: beforeSnap)
        precondition(!titleFail.verified)
        let titlePass = VoiceAgentLoop.verifyOutcome(call: .click(target: "m6b", doubleClick: true), expect: .init(kind: .titleContains, target: "m6b"), before: beforeSnap, after: connectedSnap)
        precondition(titlePass.verified)
        let dialogStillOpen = VoiceAgentLoop.verifyOutcome(call: .click(target: "Sign In"), expect: .dialogResolved, before: dialogSnap, after: dialogSnap)
        precondition(!dialogStillOpen.verified)
        let dialogClosed = VoiceAgentLoop.verifyOutcome(call: .click(target: "Sign In"), expect: .dialogResolved, before: dialogSnap, after: connectedSnap)
        precondition(dialogClosed.verified)
        let encodedSnap = String(data: try JSONEncoder().encode(browserSnap), encoding: .utf8)!
        precondition(encodedSnap.contains("\"app_profile\":\"browser\"") && encodedSnap.contains("\"tab_coverage\":\"complete\""))
        precondition(encodedSnap.contains("\"freshness\":\"remembered\"") && !encodedSnap.contains("frontPID") && !encodedSnap.contains("sceneRevision") && !encodedSnap.contains("\"menus\":[]"))

        // 3. End-to-end VoiceControl -> VoiceAgentLoop tests covering every
        //    previously failing command from the 1-hour CC.log transcript!
        let suite = "agentic-loop-check-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        final class ScriptedTransport: @unchecked Sendable {
            private let lock = NSLock()
            private var queue = [String]()
            private var callCount = 0
            var calls: Int { lock.withLock { callCount } }
            func enqueue(_ replies: [String]) { lock.withLock { queue = replies; callCount = 0 } }
            func next() -> Data {
                let s: String = lock.withLock {
                    callCount += 1
                    guard !queue.isEmpty else { return #"{"tool":"reply","text":"Done."}"# }
                    return queue.removeFirst()
                }
                return AgenticLoopChecks.envelope(s)
            }
        }
        let scripted = ScriptedTransport()

        var executed = [String]()
        var replies = [String]()
        var activeApp = "Safari"

        let voice = VoiceControl(whisper: nil, labelWorker: nil, preferences: defaults, currentEditor: { nil }) { _, _ in
            preconditionFailure("Legacy regex executor must not run when agentic loop handles the turn")
        }
        voice.setQwenTest(true)
        voice.selectQwenServer(.m6)
        voice.testProbe = { _ in .online }
        voice.agentLoop.transport = { _, _ in scripted.next() }
        voice.showReply = { replies.append($0) }
        voice.agentToolRuntime = {
            AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: activeApp,
                        frontWindow: activeApp == "Safari" ? "YouTube" : activeApp,
                        tabs: activeApp == "Safari" ? [.init(index: 1, title: "YouTube", active: true)] : [],
                        controls: [.init(label: "Home", role: "AXButton")],
                        runningApps: ["Safari", "Rex", "ChatGPT"],
                        installedApps: ["Safari", "Rex", "Screen Sharing", "ChatGPT"],
                        screenText: nil
                    )
                },
                readScreen: { _ in
                    executed.append("read_screen")
                    return [.init(text: "Search", x: 500, y: 120)]
                },
                execute: { call, _, confirmed in
                    switch call {
                    case .openApp(let name):
                        activeApp = name
                        executed.append("open_app:\(name)")
                        return "Opened \(name)"
                    case .openURL(let url, let browser):
                        executed.append(browser.map { "open_url:\(url)@\($0)" } ?? "open_url:\(url)")
                        return "Opened \(url)"
                    case .closeTab:
                        executed.append("close_tab")
                        return "Closed current tab"
                    case .closeWindow(let app):
                        executed.append("close_window:\(app ?? "front")")
                        return "Closed window"
                    case .quitApp(let name):
                        executed.append("quit_app:\(name ?? "front"):confirmed=\(confirmed)")
                        return "Quit \(name ?? "app")"
                    case .click(let target, let dbl, let anchorID, let controlID):
                        let idTag = controlID.map { "[\($0)]:" } ?? anchorID.map { "#\($0):" } ?? ""
                        executed.append("\(dbl ? "dblclick" : "click"):\(idTag)\(target)")
                        return "\(dbl ? "Double-clicked" : "Clicked") \(target)"
                    case .typeText(let text, let submit, let replace):
                        executed.append("type:\(text):submit=\(submit):replace=\(replace)")
                        return "Typed"
                    case .clipboardSet(let text):
                        executed.append("clipboard:\(text)")
                        return "Copied to clipboard."
                    case .pressMenu(let path):
                        executed.append("menu:\(path.joined(separator: "/")):confirmed=\(confirmed)")
                        return "Executed menu"
                    case .scroll(let dir, _):
                        executed.append("scroll:\(dir)")
                        return "Scrolled \(dir)"
                    case .pressKey(let keys, let count):
                        let suffix = count > 1 ? "x\(count)" : ""
                        executed.append("key:\(keys.joined(separator: "+"))\(suffix)")
                        return "Pressed \(keys.joined(separator: "+"))\(suffix)"
                    case .switchSpace(let dir):
                        executed.append("space:\(dir)")
                        return "Switched space \(dir)"
                    default:
                        executed.append("other")
                        return "OK"
                    }
                },
                confirm: { prompt, action in
                    voice.ask([.init(name: prompt, resolve: action)], selection: true)
                },
                onProgress: { voice.setAgentProgress($0) },
                settleDelay: .zero,
                verifyRetryDelay: .zero
            )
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

        // Case A: "Open YouTube" -> single-step open_url with "done":true (only 1 LLM round-trip!).
        executed.removeAll()
        scripted.enqueue([
            #"{"tool":"open_url","url":"https://www.youtube.com","done":true}"#,
        ])
        try await runTyped("Open YouTube", expect: "Opened https://www.youtube.com")
        precondition(executed == ["open_url:https://www.youtube.com"], "\(executed)")

        // Case B: Multi-step "in YouTube search bar type Nvidia" -> read_screen -> click Search -> type Nvidia!
        executed.removeAll()
        scripted.enqueue([
            #"{"tool":"read_screen"}"#,
            #"{"tool":"click","target":"Search"}"#,
            #"{"tool":"type_text","text":"Nvidia","submit":true,"replace":true}"#,
            #"{"tool":"reply","text":"Searched Nvidia on YouTube."}"#,
        ])
        try await runTyped("in YouTube search bar type Nvidia", expect: "Searched Nvidia on YouTube.")
        precondition(executed == ["read_screen", "click:Search", "type:Nvidia:submit=true:replace=true"], "\(executed)")

        // Case C: "Type into Rex: you missed some other competitors" -> open_app Rex -> type_text (works without AXValue!)
        executed.removeAll()
        scripted.enqueue([
            #"{"tool":"open_app","name":"Rex"}"#,
            #"{"tool":"type_text","text":"you missed some other competitors","submit":false}"#,
            #"{"tool":"reply","text":"Typed into Rex."}"#,
        ])
        try await runTyped("Type into Rex, you missed some other competitors", expect: "Typed into Rex.")
        precondition(executed == ["open_app:Rex", "type:you missed some other competitors:submit=false:replace=false"], "\(executed)")

        // Case D: "type into clipboard, you did not list some other competitors" -> clipboard_set!
        executed.removeAll()
        scripted.enqueue([
            #"{"tool":"clipboard_set","text":"you did not list some other competitors"}"#,
            #"{"tool":"reply","text":"Copied to clipboard."}"#,
        ])
        try await runTyped("type into clipboard, you did not list some other competitors", expect: "Copied to clipboard.")
        precondition(executed == ["clipboard:you did not list some other competitors"], "\(executed)")

        // Case E: Non-command muttering -> ignore() silently (no reply bubble spam!).
        executed.removeAll()
        let beforeIgnore = replies.count
        scripted.enqueue([#"{"tool":"ignore"}"#])
        voice.typeCommand()
        voice.edit("It's still kind of the single thing")
        voice.submit()
        try await wait { voice.phase == .idle }
        precondition(replies.count == beforeIgnore && executed.isEmpty, "ignore() must not show a reply or execute anything")
        voice.dismiss()

        // Case F: Destructive tool pauses for confirmation, executes with confirmed=true ONLY after "Yes"!
        executed.removeAll()
        scripted.enqueue([#"{"tool":"press_menu","path":["File","Close Other Tabs"]}"#])
        try await runTyped("close all other tabs", expect: "Say yes or no.")
        precondition(executed.isEmpty, "Destructive tool must not run before confirmation")
        // Confirm with "Yes" (without calling Dismiss which clears pending).
        executed.removeAll()
        scripted.enqueue([#"{"tool":"press_menu","path":["File","Close Other Tabs"]}"#])
        let beforeConfirm = replies.count
        voice.typeCommand()
        voice.edit("close all other tabs")
        voice.submit()
        try await wait { replies.count > beforeConfirm && voice.phase == .idle }
        precondition(executed.isEmpty)
        let beforeYes = replies.count
        voice.typeCommand()
        voice.edit("Yes")
        voice.submit()
        try await wait { replies.count > beforeYes && voice.phase == .idle }
        precondition(executed == ["menu:File/Close Other Tabs:confirmed=true"], "\(executed)")
        voice.dismiss()

        // Case G: close_window runs immediately without destructive refusal.
        executed.removeAll()
        scripted.enqueue([#"{"tool":"close_window","app":"Screen Sharing","done":true}"#])
        try await runTyped("close Screen Sharing", expect: "Closed window")
        precondition(executed == ["close_window:Screen Sharing"], "\(executed)")

        // Case H: Zero-observe instant commands run in 0 LLM calls!
        executed.removeAll()
        scripted.enqueue([])
        try await runTyped("scroll down", expect: "Scrolled down")
        precondition(executed == ["scroll:down"] && scripted.calls == 0, "Instant command must not call LLM: \(executed) calls=\(scripted.calls)")
        executed.removeAll()
        try await runTyped("swipe right", expect: "Switched space right")
        precondition(executed == ["space:right"] && scripted.calls == 0)
        executed.removeAll()
        try await runTyped("swipe left", expect: "Switched space left")
        precondition(executed == ["space:left"] && scripted.calls == 0)
        executed.removeAll()
        try await runTyped("go back to main desktop", expect: "Switched space main")
        precondition(executed == ["space:main"] && scripted.calls == 0)

        // Case I: Pre-loop imperative-only negation guard refuses prohibitions without calling the LLM,
        // while allowing past-tense failure complaints ("you didn't ...") so Qwen can recover!
        executed.removeAll()
        scripted.enqueue([#"{"tool":"close_tab","done":true}"#])
        try await runTyped("don't close this tab", expect: "Nothing changed.")
        precondition(executed.isEmpty && scripted.calls == 0, "Negation guard must block 'don't' before LLM")
        try await runTyped("you do not open it", expect: "Nothing changed.")
        precondition(executed.isEmpty && scripted.calls == 0, "Negation guard must block 'do not' before LLM")
        // Past-tense failure complaint / correction passes through so Qwen finishes the missed step!
        executed.removeAll()
        scripted.enqueue([#"{"tool":"read_screen"}"#, #"{"tool":"reply","text":"Reviewed screen."}"#])
        try await runTyped("you didn't select it, review screen again", expect: "Reviewed screen.")
        precondition(executed == ["read_screen"], "Correction + follow-up instruction must pass negation guard: \(executed)")

        // Case I2: Single-retry JSON recovery on malformed reply (recovers on SAME server without failover!).
        executed.removeAll()
        scripted.enqueue([
            "Sure, I will open YouTube now.",
            #"{"tool":"open_url","url":"https://www.youtube.com","done":true}"#,
        ])
        try await runTyped("Open YouTube", expect: "Opened https://www.youtube.com")
        precondition(executed == ["open_url:https://www.youtube.com"] && scripted.calls == 2, "Expected 1-retry malformed recovery on same server, got \(executed) calls=\(scripted.calls)")

        // Case J: Preview mode plans without executing or prompting!
        executed.removeAll()
        scripted.enqueue([#"{"tool":"quit_app","name":"Screen Sharing"}"#])
        voice.setPreviewOnly(true)
        try await runTyped("quit Screen Sharing", expect: "Preview: quit_app(Screen Sharing) [would confirm]")
        precondition(executed.isEmpty, "Preview mode must never dispatch")
        voice.setPreviewOnly(false)

        // Case K: Outcome verification overrides done=true when an unexpected sheet/dialog appears!
        var modalOpen = false
        let verifyLoop = VoiceAgentLoop()
        verifyLoop.transport = { _, _ in scripted.next() }
        var verifyLog = [String]()
        scripted.enqueue([
            #"{"tool":"double_click","target":"m6b","done":true,"expect":"dialog_or_change"}"#,
            #"{"tool":"click","target":"Sign In","done":true}"#,
        ])
        let verifyRuntime = AgentToolRuntime(
            observe: { _ in
                AgentWorldSnapshot(
                    frontApp: "Screen Sharing",
                    frontWindow: "Screen Sharing",
                    environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: modalOpen),
                    tabs: [],
                    controls: modalOpen ? [.init(label: "Sign In", role: "AXButton")] : [.init(label: "m6b", role: "AXRow")],
                    runningApps: ["Screen Sharing"],
                    installedApps: [],
                    frontPID: 77,
                    frontWindowID: 88,
                    sceneRevision: modalOpen ? 2 : 1
                )
            },
            readScreen: { _ in [] },
            execute: { call, _, _ in
                if case .click(let t, let dbl, _, _) = call {
                    verifyLog.append("\(dbl ? "dblclick" : "click"):\(t)")
                    if t == "m6b" { modalOpen = true }
                    return "OK"
                }
                return "OK"
            },
            confirm: { _, _ in preconditionFailure("Unexpected confirm") },
            onProgress: { _ in },
            settleDelay: .zero,
            verifyRetryDelay: .zero
        )
        let verifyOutcome = try await verifyLoop.run("connect to M6B", server: .m5, runtime: verifyRuntime)
        precondition(verifyLog == ["dblclick:m6b", "click:Sign In"], "Expected dialog continuation, got \(verifyLog), outcome=\(verifyOutcome)")

        // Case L: Automatic failover (M5 -> M6B) when the primary server times out/errors!
        QwenAdvisor.Server.testAllowDevRemote = true
        defer { QwenAdvisor.Server.testAllowDevRemote = false }
        precondition(QwenAdvisor.Server.m6b.model == "qwen4-35b-a3b-m6b")
        executed.removeAll()
        final class ServerRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items = [QwenAdvisor.Server]()
            func record(_ s: QwenAdvisor.Server) { lock.withLock { items.append(s) } }
            var all: [QwenAdvisor.Server] { lock.withLock { items } }
        }
        let serverRecorder = ServerRecorder()
        voice.selectQwenServer(.m5)
        voice.agentLoop.transport = { _, srv in
            serverRecorder.record(srv)
            if srv == .m5 { throw QwenAdvisor.Failure.timeout }
            return AgenticLoopChecks.envelope(#"{"tool":"open_url","url":"https://www.youtube.com","done":true}"#)
        }
        try await runTyped("Open YouTube", expect: "Opened https://www.youtube.com")
        precondition(serverRecorder.all == [.m5, .m6b] && executed == ["open_url:https://www.youtube.com"], "Expected M5->M6B failover, got \(serverRecorder.all) \(executed)")

        // Case M: On-demand look_at_screen registers host-owned visual anchor_id=901 with exact Quartz (x, y) and clicks it!
        let visionLoop = VoiceAgentLoop()
        visionLoop.transport = { _, _ in scripted.next() }
        var clickedAnchor: AgentWorldSnapshot.OCRItem? = nil
        scripted.enqueue([
            #"{"tool":"look_at_screen","query":"macOS_agent claude row in left sidebar"}"#,
            #"{"found":true,"label":"macOS_agent (claude)","x_pct":10,"y_pct":55,"reason":"Listed under agents below 001."}"#,
            #"{"tool":"click","target":"macOS_agent (claude)","anchor_id":901,"done":true}"#,
        ])
        let fakeFrame = AgentVisualFrame(
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            width: 1024, height: 665,
            bounds: CGRect(x: 100, y: 50, width: 1000, height: 800),
            windowID: 55, pid: 77, appName: "Rex"
        )
        let visionRuntime = AgentToolRuntime(
            observe: { _ in
                AgentWorldSnapshot(
                    frontApp: "Rex", appProfile: "terminal", frontWindow: "M5.net: macOS_agent",
                    environment: .init(readability: "not_readable", embeddedSurface: true, hasSheetOrDialog: false),
                    tabs: [], controls: [], runningApps: ["Rex"], installedApps: []
                )
            },
            readScreen: { _ in [] },
            captureScreen: { _ in fakeFrame },
            execute: { call, snap, _ in
                if case .click(_, _, let id, _) = call, let id {
                    clickedAnchor = snap.screenText?.first(where: { $0.id == id })
                }
                return "Clicked visual target"
            },
            confirm: { _, _ in preconditionFailure("Unexpected confirm") },
            onProgress: { _ in },
            settleDelay: .zero,
            verifyRetryDelay: .zero
        )
        let visionOutcome = try await visionLoop.run("Select macOS agent Claude in Rex", server: .m6, runtime: visionRuntime)
        precondition(clickedAnchor?.id == 901 && clickedAnchor?.x == 200 && clickedAnchor?.y == 490,
                     "Expected visual anchor #901 at (200, 490), got \(String(describing: clickedAnchor)), outcome=\(visionOutcome)")

        // Case N: Auto-escalation on opaque surface (empty OCR -> planner gives up -> auto look_at_screen -> clicks #901)!
        let autoVisionLoop = VoiceAgentLoop()
        autoVisionLoop.transport = { _, _ in scripted.next() }
        clickedAnchor = nil
        scripted.enqueue([
            #"{"tool":"ask_user","question":"I don't see it."}"#,
            #"{"found":true,"label":"macOS_agent (claude)","x_pct":10,"y_pct":55,"reason":"Found under agents."}"#,
            #"{"tool":"click","target":"macOS_agent (claude)","anchor_id":901,"done":true}"#,
        ])
        let autoOutcome = try await autoVisionLoop.run("Select macOS agent Claude", server: .m6, runtime: visionRuntime)
        precondition(clickedAnchor?.id == 901 && clickedAnchor?.x == 200 && clickedAnchor?.y == 490,
                     "Expected auto-escalated Vision click #901, got \(String(describing: clickedAnchor)), outcome=\(autoOutcome)")

        // Case O: Anti-hallucination pixel verification blocks click when local OCR reads unrelated text!
        let hallucinationLoop = VoiceAgentLoop()
        hallucinationLoop.transport = { _, _ in scripted.next() }
        var hallucinationClicked = false
        scripted.enqueue([
            #"{"tool":"look_at_screen","query":"Claude","region":"left"}"#,
            #"{"reason":"hallucinated","found":true,"label":"Claude","x_pct":40,"y_pct":45}"#,
            #"{"tool":"reply","text":"Claude is not visible in this window."}"#,
        ])
        let mismatchFrame = AgentVisualFrame(
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            width: 1024, height: 665,
            bounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
            windowID: 55, pid: 77, appName: "Rex",
            verifyPoint: { _, _, _ in .mismatch(observedText: ["dusty-vale", "zsh ~", "user@host.local"]) }
        )
        let mismatchRuntime = AgentToolRuntime(
            observe: { _ in
                AgentWorldSnapshot(
                    frontApp: "Rex", appProfile: "terminal", frontWindow: "zsh ~",
                    environment: .init(readability: "not_readable", embeddedSurface: true, hasSheetOrDialog: false),
                    tabs: [], controls: [], runningApps: ["Rex"], installedApps: []
                )
            },
            readScreen: { _ in [] },
            captureScreen: { _ in mismatchFrame },
            execute: { _, _, _ in hallucinationClicked = true; return "Clicked" },
            confirm: { _, _ in preconditionFailure("Unexpected confirm") },
            onProgress: { _ in },
            settleDelay: .zero,
            verifyRetryDelay: .zero
        )
        let mismatchOutcome = try await hallucinationLoop.run("Select macOS agent Claude in Rex", server: .m6b, runtime: mismatchRuntime)
        precondition(!hallucinationClicked, "Hallucinated visual target must NEVER be clicked: \(mismatchOutcome)")

        // Case P: Post-confirmation multi-step continuation!
        // Step 1 pauses for Yes/No on quit_app(done=false); saying "Yes" executes quit_app AND resumes Step 2 (open_app Safari)!
        executed.removeAll()
        voice.selectQwenServer(.m6b)
        voice.agentLoop.transport = { _, _ in scripted.next() }
        scripted.enqueue([
            #"{"tool":"quit_app","name":"Screen Sharing"}"#,
            #"{"tool":"open_app","name":"Safari","done":true}"#,
        ])
        let beforeCont = replies.count
        voice.typeCommand()
        voice.edit("quit Screen Sharing and open Safari")
        voice.submit()
        try await wait { replies.count > beforeCont && voice.phase == .idle }
        precondition(executed.isEmpty, "Must pause before executing quit_app")
        let beforeContYes = replies.count
        voice.typeCommand()
        voice.edit("Yes")
        voice.submit()
        try await wait { replies.count > beforeContYes && voice.phase == .idle }
        precondition(executed == ["quit_app:Screen Sharing:confirmed=true", "open_app:Safari"],
                     "Expected full post-confirmation continuation, got \(executed)")
        voice.dismiss()

        // Case Q: Parallel in-process Jeff runs concurrently alongside Qwen on Step 1!
        final class JeffCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var seenOptions = [String]()
            func record(_ opts: [String]) { lock.withLock { seenOptions = opts } }
            var options: [String] { lock.withLock { seenOptions } }
        }
        let jeffCounter = JeffCounter()
        voice.agentLoop.parallelJeffChooser = { _, _, _, opts in
            jeffCounter.record(opts)
            return JeffChooser.Choice(index: 0, confidence: 0.94, modelMilliseconds: 68)
        }
        executed.removeAll()
        scripted.enqueue([#"{"tool":"click","target":"Home","done":true}"#])
        try await runTyped("click Home", expect: "Clicked Home")
        precondition(jeffCounter.options == ["Home (button)"], "Expected concurrent Jeff to receive control shortlist, got \(jeffCounter.options)")
        voice.agentLoop.parallelJeffChooser = nil

        // Case R: After executing a tool action on an embedded surface, calling `reply` MUST finish immediately
        // without triggering spurious auto_ocr or auto_vision!
        let noAutoAfterActionLoop = VoiceAgentLoop()
        noAutoAfterActionLoop.transport = { _, _ in scripted.next() }
        var extraOCRCalls = 0
        var extraVisionCalls = 0
        scripted.enqueue([
            #"{"tool":"type_text","text":"Nvidia","submit":true,"replace":true}"#,
            #"{"tool":"reply","text":"Searched for Nvidia on YouTube."}"#,
        ])
        let embeddedSafariRuntime = AgentToolRuntime(
            observe: { _ in
                AgentWorldSnapshot(
                    frontApp: "Safari", appProfile: "browser", frontWindow: "YouTube",
                    environment: .init(readability: "partial", embeddedSurface: true, hasSheetOrDialog: false),
                    tabs: [.init(index: 1, title: "YouTube", active: true)],
                    controls: [.init(id: "c1", label: "Search or ask a question", role: "field", container: "web page", pos: "top")],
                    runningApps: ["Safari"], installedApps: []
                )
            },
            readScreen: { _ in extraOCRCalls += 1; return [] },
            captureScreen: { _ in extraVisionCalls += 1; return fakeFrame },
            execute: { _, _, _ in "Typed Nvidia and pressed Return" },
            confirm: { _, _ in preconditionFailure("Unexpected confirm") },
            onProgress: { _ in },
            settleDelay: .zero,
            verifyRetryDelay: .zero
        )
        let noAutoOutcome = try await noAutoAfterActionLoop.run("search Nvidia", server: .m6b, runtime: embeddedSafariRuntime)
        precondition(extraOCRCalls == 0 && extraVisionCalls == 0,
                     "Must NOT trigger auto_ocr/auto_vision after an action already succeeded: ocr=\(extraOCRCalls), vision=\(extraVisionCalls), outcome=\(noAutoOutcome)")

        // Case S: Cropped look_at_screen(region: "left") miss automatically attaches full-window OCR fallback
        // so targets outside the 30% left crop (e.g. Claude in another pane) are found and clicked!
        let cropFallbackLoop = VoiceAgentLoop()
        cropFallbackLoop.transport = { _, _ in scripted.next() }
        var cropClickedAnchor: AgentWorldSnapshot.OCRItem?
        scripted.enqueue([
            #"{"tool":"look_at_screen","query":"macOS Agent with Claude","region":"left"}"#,
            #"{"reason":"Only saw This Mac and bold-shoal in left 30%","found":false,"label":""}"#,
            #"{"tool":"click","target":"macOS_agent claude","anchor_id":1,"done":true}"#,
        ])
        let cropFallbackRuntime = AgentToolRuntime(
            observe: { _ in
                AgentWorldSnapshot(
                    frontApp: "Rex", appProfile: "terminal", frontWindow: "m5-magent - bold-shoal",
                    environment: .init(readability: "not_readable", embeddedSurface: true, hasSheetOrDialog: false),
                    tabs: [], controls: [], runningApps: ["Rex"], installedApps: []
                )
            },
            readScreen: { _ in [.init(id: 1, text: "macOS_agent claude", pos: "center", x: 420, y: 460)] },
            captureScreen: { _ in fakeFrame },
            execute: { call, snap, _ in
                if case .click(_, _, let id, _) = call, let id {
                    cropClickedAnchor = snap.screenText?.first(where: { $0.id == id })
                }
                return "Clicked macOS_agent claude"
            },
            confirm: { _, _ in preconditionFailure("Unexpected confirm") },
            onProgress: { _ in },
            settleDelay: .zero,
            verifyRetryDelay: .zero
        )
        let cropOutcome = try await cropFallbackLoop.run("In Rex select macOS Agent with Claude", server: .m6b, runtime: cropFallbackRuntime)
        precondition(cropClickedAnchor?.id == 1 && cropClickedAnchor?.x == 420,
                     "Expected cropped Vision miss to surface full-window OCR anchor #1, got \(String(describing: cropClickedAnchor)), outcome=\(cropOutcome)")

        // Case T: Whisper hints MUST NEVER hardcode off-Space brands (like "Claude" or "MacTop");
        // hints come strictly from explicit user custom vocabulary and currently visible apps/tabs.
        let hints = SpeechScene.whisperHints(custom: [], applications: ["Safari", "Finder", "Calculator"])
        precondition(hints == ["Safari", "Finder", "Calculator"], "Expected strictly visible apps without hardcoded brands, got \(hints)")
        precondition(!hints.contains("Claude") && !hints.contains("MacTop"), "Must NEVER inject hardcoded Claude/MacTop into Whisper hints: \(hints)")
        let customHints = SpeechScene.whisperHints(custom: ["ANEMLL"], applications: ["Safari"])
        precondition(customHints == ["ANEMLL", "Safari"], "Custom user vocabulary should precede visible apps: \(customHints)")

        // Case U: Build 27 checks — Safari active-tab titleContains, Order History non-sensitive vs Place order sensitive, Cmd+Down safe.
        let safariBefore = AgentWorldSnapshot(
            frontApp: "Safari", appProfile: "browser", frontWindow: "",
            tabs: [.init(index: 1, title: "Google", active: true)],
            controls: [], runningApps: ["Safari"], installedApps: []
        )
        let safariAfter = AgentWorldSnapshot(
            frontApp: "Safari", appProfile: "browser", frontWindow: "",
            tabs: [.init(index: 1, title: "Amazon.com: Your Orders", active: true)],
            controls: [], runningApps: ["Safari"], installedApps: []
        )
        let tabTitleCheck = VoiceAgentLoop.verifyOutcome(
            call: .openURL(url: "https://www.amazon.com/gp/css/order-history"),
            expect: .init(kind: .titleContains, target: "Amazon"),
            before: safariBefore, after: safariAfter
        )
        precondition(tabTitleCheck.verified, "Safari active tab title must satisfy titleContains even when CGWindow frontWindow is empty")
        precondition(!VoiceControl.isSensitiveAction("Order History"), "Order History navigation must not be gated as destructive")
        precondition(!VoiceControl.isSensitiveAction("Your Orders"), "Your Orders navigation must not be gated as destructive")
        precondition(!VoiceControl.isSensitiveAction("Returns & Orders"), "Returns & Orders must not be gated as destructive")
        precondition(VoiceControl.isSensitiveAction("Place your order"), "Place your order MUST remain confirmation-gated")
        precondition(!AgentToolCall.pressKey(keys: ["cmd", "down"]).requiresConfirmation(snapshot: safariAfter),
                     "Cmd+Down page-bottom jump must not require confirmation")

        // Case V: Build 29 Stage-6 Phase 1 checks — honest outcome verification, delta snapshots,
        // window transition OCR reset, Delete order history safety, active task persistence,
        // "No, ..." correction pass-through, and Qwen green activity callbacks.
        precondition(VoiceControl.isSensitiveAction("Delete order history"),
                     "Delete order history MUST remain confirmation-gated")
        precondition(VoiceControl.isSensitiveAction("Remove from order history"),
                     "Remove from order history MUST remain confirmation-gated")

        // V1: Honest outcome checks (6 reproduced false-success regressions).
        let beforeNotes = AgentWorldSnapshot(
            frontApp: "Safari", frontWindow: "YouTube", frontFullscreen: false, spaceEpoch: 1,
            environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false, regions: [.init(name: "toolbar", count: 3)]),
            tabs: [], controls: [], runningApps: ["Safari", "Notes", "Screen Sharing"], installedApps: [],
            frontPID: 100, frontWindowID: 1001, sceneRevision: 5
        )
        let wrongNotes = AgentWorldSnapshot(
            frontApp: "Notes", frontWindow: "Quick Note", frontFullscreen: false, spaceEpoch: 1,
            environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false, regions: [.init(name: "toolbar", count: 2)]),
            tabs: [], controls: [], runningApps: ["Safari", "Notes", "Screen Sharing"], installedApps: [],
            frontPID: 200, frontWindowID: 2001, sceneRevision: 6
        )
        precondition(!VoiceAgentLoop.verifyOutcome(call: .openApp(name: "Screen Sharing"), expect: .appChange, before: beforeNotes, after: wrongNotes).verified,
                     "Opening Notes when Screen Sharing was requested MUST fail verification")
        precondition(!VoiceAgentLoop.verifyOutcome(call: .switchSpace(direction: "right"), expect: .spaceChange, before: beforeNotes, after: wrongNotes).verified,
                     "PID change without spaceEpoch/fullscreen change MUST fail spaceChange verification")
        var spaceChanged = wrongNotes
        spaceChanged.spaceEpoch = 2
        precondition(VoiceAgentLoop.verifyOutcome(call: .switchSpace(direction: "right"), expect: .spaceChange, before: beforeNotes, after: spaceChanged).verified,
                     "spaceEpoch change MUST pass spaceChange verification")
        precondition(!VoiceAgentLoop.verifyOutcome(call: .click(target: "Sidebar"), expect: .init(kind: .focusInRegion, target: "sidebar"), before: beforeNotes, after: wrongNotes).verified,
                     "Unrelated sceneRevision bump MUST fail focusInRegion verification")
        var sidebarSnap = wrongNotes
        sidebarSnap.environment = .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false, regions: [.init(name: "sidebar", count: 5)])
        precondition(!VoiceAgentLoop.verifyOutcome(call: .click(target: "Sidebar"), expect: .init(kind: .focusInRegion, target: "sidebar"), before: beforeNotes, after: sidebarSnap).verified,
                     "Seeing sidebar in regions WITHOUT focusedContainer MUST fail focusInRegion verification")
        sidebarSnap.focusedContainer = "sidebar list"
        precondition(VoiceAgentLoop.verifyOutcome(call: .click(target: "Sidebar"), expect: .init(kind: .focusInRegion, target: "sidebar"), before: beforeNotes, after: sidebarSnap).verified,
                     "Matching focusedContainer MUST pass focusInRegion verification")

        // V2: Incremental DeltaSnapshot omits unchanged static arrays on Step 2+.
        let fullA = AgentWorldSnapshot(
            frontApp: "Safari", appProfile: "browser", frontWindow: "Amazon",
            tabs: [.init(index: 1, title: "Amazon", active: true)],
            controls: [
                .init(id: "c1", label: "Search", role: "field", container: "toolbar", pos: "top", x: 300, y: 40),
                .init(id: "c2", label: "Search Amazon", role: "field", container: "web page", pos: "top", x: 400, y: 120),
            ],
            menus: ["File → New Window", "View → Reload Page"],
            windows: [.init(app: "Mail", title: "Inbox", visibility: "covered", freshness: "remembered", ageSeconds: 12, display: nil, rememberedTabs: nil)],
            runningApps: ["Safari", "Mail", "Rex", "Finder", "Notes"],
            installedApps: ["Safari", "Mail", "Rex", "Finder", "Notes", "Screen Sharing"],
            frontPID: 100, frontWindowID: 1001, sceneRevision: 1
        )
        let fullJSON = String(data: try JSONEncoder().encode(fullA), encoding: .utf8)!
        let deltaJSON = VoiceAgentLoop.encodeDeltaJSON(current: fullA, previous: fullA)
        precondition(deltaJSON.contains("\"controls_unchanged\":true"), "Unchanged step delta must mark controls_unchanged: \(deltaJSON)")
        precondition(!deltaJSON.contains("\"running_apps\""), "Same-app delta must omit static running_apps: \(deltaJSON)")
        precondition(deltaJSON.count < fullJSON.count / 2, "Delta (\(deltaJSON.count)B) must be far smaller than full (\(fullJSON.count)B)")

        // V3: Window/app transition resets didReadScreen so second read_screen runs in new app,
        // and onQwenActivity fires "Qwen" then nil cleanly.
        let transitionLoop = VoiceAgentLoop()
        transitionLoop.transport = { _, _ in scripted.next() }
        var readApps = [String]()
        var activePID: pid_t = 10
        var activeWinID: CGWindowID = 101
        var activeName = "Safari"
        var qwenActivityLog = [String]()
        scripted.enqueue([
            #"{"tool":"read_screen"}"#,
            #"{"tool":"open_app","name":"Rex"}"#,
            #"{"tool":"read_screen"}"#,
            #"{"tool":"reply","text":"Read both apps."}"#,
        ])
        let transitionRuntime = AgentToolRuntime(
            observe: { _ in
                AgentWorldSnapshot(
                    frontApp: activeName, frontWindow: activeName,
                    tabs: [], controls: [], runningApps: ["Safari", "Rex"], installedApps: [],
                    frontPID: activePID, frontWindowID: activeWinID, sceneRevision: Int(activePID)
                )
            },
            readScreen: { _ in
                readApps.append(activeName)
                return [.init(id: 1, text: "\(activeName) text", x: 100, y: 100)]
            },
            execute: { call, _, _ in
                if case .openApp(let app) = call {
                    activeName = app
                    activePID = 20
                    activeWinID = 202
                    return "Opened \(app)"
                }
                return "OK"
            },
            confirm: { _, _ in preconditionFailure("Unexpected confirm") },
            onProgress: { _ in },
            onQwenActivity: { kind in qwenActivityLog.append(kind ?? "idle") },
            settleDelay: .zero,
            verifyRetryDelay: .zero
        )
        let transOutcome = try await transitionLoop.run("read Safari then open Rex and read it", server: .m6b, runtime: transitionRuntime)
        precondition(transOutcome == .replied("Read both apps."), "Expected transition reply, got \(transOutcome)")
        precondition(readApps == ["Safari", "Rex"], "Second read_screen MUST execute after app transition, got \(readApps)")
        precondition(qwenActivityLog.first == "Qwen" && qwenActivityLog.last == "idle",
                     "onQwenActivity must fire Qwen and reset to idle, got \(qwenActivityLog)")

        // V4: ActiveTaskState persists across ask_user and "No, ..." correction passes negation guard.
        let taskLoop = VoiceAgentLoop()
        taskLoop.transport = { _, _ in scripted.next() }
        scripted.enqueue([#"{"tool":"ask_user","question":"Did you mean M6 or M6B?"}"#])
        _ = try await taskLoop.run("connect to M6", server: .m6b, runtime: transitionRuntime)
        precondition(taskLoop.taskState?.status == "awaiting_clarification" && taskLoop.taskState?.goal == "connect to M6",
                     "Expected persistent taskState awaiting_clarification, got \(String(describing: taskLoop.taskState))")
        executed.removeAll()
        scripted.enqueue([#"{"tool":"open_app","name":"Rex","done":true}"#])
        try await runTyped("No, open Rex instead", expect: "Opened Rex")
        precondition(executed == ["open_app:Rex"], "Correction starting with 'No, ...' must pass negation guard, got \(executed)")

        // Case W: Build 30 universal imperative-only negation guard checks.
        // Imperative prohibitions MUST block; past-tense failure feedback & diagnostics MUST pass!
        precondition(VoiceControl.isImperativeNegation("don't close this window"))
        precondition(VoiceControl.isImperativeNegation("you do not open it"))
        precondition(VoiceControl.isImperativeNegation("never delete that"))
        precondition(VoiceControl.isImperativeNegation("stop"))
        precondition(VoiceControl.isImperativeNegation("cancel"))
        precondition(VoiceControl.isImperativeNegation("no"))
        precondition(VoiceControl.isImperativeNegation("no, don't search"))
        precondition(!VoiceControl.isImperativeNegation("you did not search in other history"))
        precondition(!VoiceControl.isImperativeNegation("ok now you know their history but you didn't search for bicycle tires"))
        precondition(!VoiceControl.isImperativeNegation("Yes, it's open, but you didn't search for order history"))
        precondition(!VoiceControl.isImperativeNegation("analyze transcript and figure out why it cannot do damn thing"))
        precondition(!VoiceControl.isImperativeNegation("check all orders, not just what you see on screen"))
        precondition(!VoiceControl.isImperativeNegation("No, open Rex instead"))

        // Case X: Build 33 handoff items 1–4 & 6 ("done when" checks).
        // X1 (Item 1): Unrelated question after clarification gets its own task ID and CANNOT complete the first goal!
        let idLoop = VoiceAgentLoop()
        idLoop.transport = { _, _ in scripted.next() }
        var idExecuted = [String]()
        var idObserves = 0
        let idRuntime = AgentToolRuntime(
            observe: { _ in
                idObserves += 1
                return AgentWorldSnapshot(
                    frontApp: "Safari", frontWindow: "Home",
                    tabs: [.init(index: 1, title: "Home", active: true)],
                    controls: [.init(id: "c1", label: "Home", role: "AXButton")],
                    runningApps: ["Safari", "Rex"], installedApps: [],
                    focusedContainer: "web page", frontPID: 50, frontWindowID: 500, sceneRevision: idObserves
                )
            },
            readScreen: { _ in [] },
            execute: { call, _, _ in
                switch call {
                case .openApp(let app):
                    idExecuted.append("open_app:\(app)")
                    return "Opened \(app)"
                case .openURL(let url, _):
                    idExecuted.append("open_url:\(url)")
                    return "Opened \(url)"
                case .click(let t, _, _, _):
                    idExecuted.append("click:\(t)")
                    return "Clicked \(t)"
                case .typeText(let txt, _, _):
                    idExecuted.append("type:\(txt)")
                    return "Typed"
                default:
                    return "OK"
                }
            },
            confirm: { _, _ in preconditionFailure("Unexpected confirm") },
            onProgress: { _ in },
            settleDelay: .zero,
            verifyRetryDelay: .zero
        )
        scripted.enqueue([#"{"tool":"ask_user","question":"Did you mean M6 or M6B?"}"#])
        _ = try await idLoop.run("connect to M6", server: .m6b, runtime: idRuntime)
        let t1 = idLoop.tasks.last!
        precondition(t1.status == "awaiting_clarification", "Expected t1 awaiting_clarification, got \(t1.status)")

        scripted.enqueue([#"{"tool":"reply","text":"Safari and Rex are open."}"#])
        _ = try await idLoop.run("What windows are open?", server: .m6b, runtime: idRuntime)
        let t2 = idLoop.tasks.last!
        precondition(t2.id != t1.id && t2.status == "completed", "Unrelated question must get its own completed ID: t1=\(t1.id) t2=\(t2.id)")
        precondition(idLoop.task(id: t1.id)?.status == "awaiting_clarification",
                     "Unrelated question MUST NOT complete t1! Got \(String(describing: idLoop.task(id: t1.id)?.status))")

        // Continuing t1 via 35B task_relation:"continue" attaches back to t1 without phrase rules!
        scripted.enqueue([#"{"tool":"reply","text":"Connecting to M6B.","task_relation":"continue","task_id":"\#(t1.id)"}"#])
        _ = try await idLoop.run("M6B please", server: .m6b, runtime: idRuntime)
        precondition(idLoop.task(id: t1.id)?.status == "completed", "35B continue must complete t1")

        // X2 (Item 2): A question NEVER dispatches a click!
        idExecuted.removeAll()
        scripted.enqueue([
            #"{"tool":"click","target":"Home","done":true}"#,
            #"{"tool":"reply","text":"The Home button is visible."}"#,
        ])
        let qRes = try await idLoop.run("What button is visible?", server: .m6b, runtime: idRuntime)
        precondition(idExecuted.isEmpty && qRes == .replied("The Home button is visible."),
                     "Plain question MUST NEVER dispatch click: exec=\(idExecuted) res=\(qRes)")
        precondition(idLoop.tasks.last?.steps.first?.status == .contradicted,
                     "Blocked click on question must be recorded as contradicted")

        // X3 (Item 2): Opening a bare site homepage does NOT complete "open and search"!
        idExecuted.removeAll()
        scripted.enqueue([
            #"{"tool":"open_url","url":"https://www.amazon.com","done":true}"#,
            #"{"tool":"type_text","text":"bicycle tires","submit":true,"done":true}"#,
        ])
        let compoundRes = try await idLoop.run("Open Amazon and search for bicycle tires", server: .m6b, runtime: idRuntime)
        precondition(idExecuted == ["open_url:https://www.amazon.com", "type:bicycle tires"],
                     "Bare homepage open_url MUST continue to search step, got \(idExecuted), res=\(compoundRes)")

        // X4 (Item 3): Failed multi-step task resumes from last verified step on retry WITHOUT redoing Step 1!
        var failStep2Once = true
        var retryExecuted = [String]()
        var retryObserves = 0
        final class PromptBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = ""
            func set(_ v: String) { lock.withLock { value = v } }
            var text: String { lock.withLock { value } }
        }
        let lastResumePrompt = PromptBox()
        let retryLoop = VoiceAgentLoop()
        retryLoop.transport = { data, _ in
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let msgs = obj["messages"] as? [[String: String]],
               let firstUser = msgs.first(where: { $0["role"] == "user" })?["content"] {
                lastResumePrompt.set(firstUser)
            }
            return scripted.next()
        }
        var currentFront = "Finder"
        let retryRuntime = AgentToolRuntime(
            observe: { _ in
                retryObserves += 1
                return AgentWorldSnapshot(
                    frontApp: currentFront, appProfile: currentFront == "Safari" ? "browser" : "native",
                    frontWindow: currentFront,
                    tabs: [], controls: [.init(id: "c1", label: "Search", role: "AXSearchField")],
                    runningApps: ["Finder", "Safari"], installedApps: [],
                    focusedContainer: "window", frontPID: currentFront == "Safari" ? 20 : 10, frontWindowID: 100, sceneRevision: retryObserves
                )
            },
            readScreen: { _ in [] },
            execute: { call, _, _ in
                switch call {
                case .openApp(let app):
                    currentFront = app
                    retryExecuted.append("open_app:\(app)")
                    return "Opened \(app)"
                case .click(let target, _, _, _):
                    if failStep2Once {
                        failStep2Once = false
                        throw VoiceFailure("Temporary click error")
                    }
                    retryExecuted.append("click:\(target)")
                    return "Clicked \(target)"
                case .typeText(let txt, _, _):
                    retryExecuted.append("type:\(txt)")
                    return "Typed"
                default: return "OK"
                }
            },
            confirm: { _, _ in preconditionFailure("Unexpected confirm") },
            onProgress: { _ in },
            settleDelay: .zero,
            verifyRetryDelay: .zero
        )
        // Initial attempt: Step 1 verifies open_app(Safari), Step 2 fails, Step 3 planner unavailable -> task kept as failed!
        scripted.enqueue([
            #"{"tool":"open_app","name":"Safari"}"#,
            #"{"tool":"click","target":"Search"}"#,
            "not valid json at all",
            "still not valid json",
        ])
        _ = try await retryLoop.run("Open Safari and search Nvidia", server: .m6b, runtime: retryRuntime)
        let failedTask = retryLoop.tasks.last!
        precondition(failedTask.status == "failed" && failedTask.verifiedSteps.count == 1,
                     "Failed task must keep its verified Step 1: \(failedTask)")
        let observesBeforeRetry = retryObserves

        // Retry from failed task: fresh observe, prompt carries verified Step 1, executes ONLY remaining steps!
        retryExecuted.removeAll()
        scripted.enqueue([
            #"{"tool":"click","target":"Search"}"#,
            #"{"tool":"type_text","text":"Nvidia","submit":true,"done":true}"#,
        ])
        let retryRes = try await retryLoop.run(failedTask.utterance, server: .m6b, runtime: retryRuntime, retryTaskID: failedTask.id)
        precondition(retryObserves > observesBeforeRetry, "Retry MUST observe screen fresh")
        precondition(lastResumePrompt.text.contains("verified_steps=[open_app(Safari)"), "Retry prompt must include verified steps")
        precondition(retryExecuted == ["click:Search", "type:Nvidia"], "Retry MUST NOT redo verified open_app(Safari): \(retryExecuted), res=\(retryRes)")
        precondition(retryLoop.task(id: failedTask.id)?.status == "completed" && retryLoop.task(id: failedTask.id)?.retryCount == 1,
                     "Retried task must complete with retryCount=1")
        // Privacy check: typed payload text ("Nvidia") must NOT appear in StepRecord.detail!
        let stepDetails = retryLoop.task(id: failedTask.id)!.steps.map(\.detail).joined(separator: " ")
        precondition(!stepDetails.contains("Nvidia"), "StepRecord must never store typed field values: \(stepDetails)")

        // X5 (Item 6): DeltaSnapshot reports cleared tabs/controls and coverage/focus changes explicitly.
        var emptyB = fullA
        emptyB.tabs = []
        emptyB.controls = []
        emptyB.tabCoverage = "none"
        emptyB.axPartial = true
        emptyB.focusedContainer = "sidebar list"
        let clearedDelta = VoiceAgentLoop.encodeDeltaJSON(current: emptyB, previous: fullA)
        precondition(clearedDelta.contains("\"tabs_cleared\":true") && clearedDelta.contains("\"controls_cleared\":true")
                     && clearedDelta.contains("\"tab_coverage\":\"none\"") && clearedDelta.contains("\"ax_partial\":true")
                     && clearedDelta.contains("\"focused_container\":\"sidebar list\""),
                     "DeltaSnapshot must report cleared lists and coverage/focus changes: \(clearedDelta)")

        // Case Y: Build 34 offline / Qwen-unavailable automatic fallback to in-process Core AI Gemma 4 E2B!
        // Y1: Qwen OFF -> "Open X" routes through VoiceAgentLoop via localPlanner (never fires Qwen activity!),
        // and "Open Safari" executes via instant path with 0 LLM calls.
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func inc() { lock.withLock { n += 1 } }
            var value: Int { lock.withLock { n } }
        }
        let localCalls = CounterBox()
        voice.setQwenTest(false)
        voice.agentLoop.transport = { _, _ in preconditionFailure("Qwen transport MUST NOT be called when Qwen is off") }
        voice.agentLoop.localPlanner = { _ in
            localCalls.inc()
            return #"{"tool":"open_url","url":"https://x.com","done":true}"#
        }
        executed.removeAll()
        try await runTyped("Open X", expect: "Opened https://x.com")
        precondition(executed == ["open_url:https://x.com"] && localCalls.value == 1,
                     "Offline 'Open X' must run via local Gemma planner: exec=\(executed) calls=\(localCalls.value)")

        // Y2: Qwen ON, but ALL Qwen servers offline/throw -> automatic failover to local Gemma E2B!
        voice.setQwenTest(true)
        voice.selectQwenServer(.m6b)
        voice.testProbe = { _ in .online }
        voice.agentLoop.transport = { _, _ in throw QwenAdvisor.Failure.incomplete }
        executed.removeAll()
        try await runTyped("Open X", expect: "Opened https://x.com")
        precondition(executed == ["open_url:https://x.com"] && localCalls.value == 2,
                     "Qwen outage must auto-fallback to local Gemma planner: exec=\(executed) calls=\(localCalls.value)")
        voice.agentLoop.localPlanner = nil

        // Y3: compactForLocalPlanner keeps active tab (>6) and content-area search fields inside the 16-control cap.
        let bigTabs = (1...10).map { AgentWorldSnapshot.TabItem(index: $0, title: "Tab \($0)", active: $0 == 9) }
        var bigControls = (1...22).map { AgentWorldSnapshot.ControlItem(id: "c\($0)", label: "Link \($0)", role: "AXLink", container: "web page") }
        bigControls.append(.init(id: "c23", label: "Search all orders", role: "AXSearchField", container: "web page"))
        let bigSnap = AgentWorldSnapshot(
            frontApp: "Safari", appProfile: "browser", frontWindow: "Tab 9",
            tabs: bigTabs, controls: bigControls, runningApps: [], installedApps: []
        )
        let compactSnap = VoiceAgentLoop.compactForLocalPlanner(bigSnap, query: "find item")
        precondition(compactSnap.tabs.count == 6 && compactSnap.tabs.contains(where: { $0.index == 9 && $0.active }),
                     "Compact local snapshot must preserve active tab #9")
        precondition(compactSnap.controls.count == 16 && compactSnap.controls.contains(where: { $0.id == "c23" }),
                     "Compact local snapshot must preserve content-area AXSearchField")

        // Case Z: Build 35 universal multi-step visual inspection (20 steps, 10 Vision calls,
        // browser-aware open_url, multi-clause compound guard, press_key repeat count,
        // unlabeled scrubber .noText acceptance, and dynamic observation resets on UI actions).
        precondition(AgentToolCall.parse(raw: #"{"tool":"open_url","url":"youtube.com","browser":"Google Chrome"}"#)
                     == .openURL(url: "https://youtube.com", browser: "Google Chrome"))
        precondition(AgentToolCall.parse(raw: #"{"tool":"press_key","keys":["right"],"count":4}"#)
                     == .pressKey(keys: ["right"], count: 4))
        precondition(AgentToolCall.parse(raw: #"{"tool":"press_key","keys":["right"],"count":99}"#)
                     == .pressKey(keys: ["right"], count: 10))
        // Media seek keys require NO confirmation in browsers, but STILL confirm in terminals!
        precondition(!AgentToolCall.pressKey(keys: ["5"]).requiresConfirmation(frontApp: "Google Chrome"))
        precondition(!AgentToolCall.pressKey(keys: ["l"], count: 3).requiresConfirmation(frontApp: "Google Chrome"))
        precondition(!AgentToolCall.pressKey(keys: ["."]).requiresConfirmation(frontApp: "Safari"))
        precondition(AgentToolCall.pressKey(keys: ["5"]).requiresConfirmation(frontApp: "Terminal"))
        precondition(AgentToolCall.pressKey(keys: ["k"]).requiresConfirmation(frontApp: "Rex"))

        // Structural multi-clause guard checks (zero app/site hardcoding):
        let skydivePrompt = "open chrome, go to the latest openai skydive demo, scrub to the half way point and find the frame with the video editor on screen"
        precondition(VoiceAgentLoop.substantiveClauseCount(in: skydivePrompt) == 4)
        precondition(VoiceAgentLoop.substantiveClauseCount(in: "No, open Rex instead") == 1)
        precondition(VoiceAgentLoop.isEarlyStepForCompoundGoal(call: .openApp(name: "Google Chrome"), utterance: skydivePrompt, actionsCompleted: 1))
        precondition(VoiceAgentLoop.isEarlyStepForCompoundGoal(call: .openURL(url: "https://www.youtube.com/results?search_query=openai+skydive+demo", browser: "Google Chrome"), utterance: skydivePrompt, actionsCompleted: 2))
        precondition(!VoiceAgentLoop.isEarlyStepForCompoundGoal(call: .openApp(name: "Rex"), utterance: "No, open Rex instead", actionsCompleted: 1))
        precondition(!VoiceAgentLoop.isEarlyStepForCompoundGoal(call: .openURL(url: "https://www.youtube.com/results?search_query=Nvidia"), utterance: "Open YouTube and search Nvidia", actionsCompleted: 1))

        // Full 11-step iterative visual video-scrubbing & frame-search workflow:
        // Tests: >8 steps (11 steps), >2 Vision calls (4 local Vision calls), .noText unlabeled scrubber
        // accepted on local Gemma Vision without remote fallback, Step 1 & Step 2 premature done=true
        // overridden by compound guard, and press_key count=3 seeking until video editor frame is found!
        let scrubLoop = VoiceAgentLoop()
        let scrubRemoteVisionCalls = CounterBox()
        let scrubLocalVisionCalls = CounterBox()
        var scrubActions = [String]()
        var scrubFrontApp = "Finder"
        scrubLoop.transport = { data, _ in
            if let body = String(data: data, encoding: .utf8), body.contains("data:image/jpeg") {
                scrubRemoteVisionCalls.inc()
                preconditionFailure("Local Vision with .noText/scene check must NOT fall back to remote Vision")
            }
            return scripted.next()
        }
        scrubLoop.localVision = { _, _, _ in
            scrubLocalVisionCalls.inc()
            switch scrubLocalVisionCalls.value {
            case 1:
                // Step 4: Locate unlabeled 50% scrubber bar point (.noText -> must verify locally!).
                return AgentVisualFinding(found: true, label: "", xPct: 50, yPct: 88, reason: "Video progress bar midpoint at bottom")
            case 2:
                // Step 6: Inspect frame at 50% -> not the video editor yet.
                return AgentVisualFinding(found: false, label: "", xPct: nil, yPct: nil, reason: "Shows a terminal window at 03:15, not a video editor")
            case 3:
                // Step 8: Inspect frame after seeking right x3 -> still browser.
                return AgentVisualFinding(found: false, label: "", xPct: nil, yPct: nil, reason: "Shows browser tab at 03:30, no video editor yet")
            default:
                // Step 10: Inspect frame after seeking right x2 -> video editor visible!
                return AgentVisualFinding(found: true, label: "", xPct: nil, yPct: nil, reason: "Video editor timeline and preview visible at 03:40")
            }
        }
        scripted.enqueue([
            // Step 1: Planner mistakenly sets done=true after opening Chrome -> compound guard MUST continue!
            #"{"tool":"open_app","name":"Google Chrome","done":true}"#,
            // Step 2: Planner mistakenly sets done=true after opening YouTube search -> compound guard MUST continue!
            #"{"tool":"open_url","url":"https://www.youtube.com/results?search_query=openai+skydive+demo","browser":"Google Chrome","done":true}"#,
            // Step 3: Click video result
            #"{"tool":"click","target":"OpenAI Skydive Demo","control_id":"c1"}"#,
            // Step 4: Vision #1 — locate unlabeled scrubber 50% point
            #"{"tool":"look_at_screen","query":"find 50% midpoint of video progress bar","region":"full"}"#,
            // Step 5: Click visual scrubber anchor #901
            #"{"tool":"click","target":"video progress bar midpoint","anchor_id":901}"#,
            // Step 6: Vision #2 — inspect frame at 50%
            #"{"tool":"look_at_screen","query":"is a video editor visible on screen?","region":"full"}"#,
            // Step 7: Seek forward 3 steps
            #"{"tool":"press_key","keys":["right"],"count":3}"#,
            // Step 8: Vision #3 — inspect frame
            #"{"tool":"look_at_screen","query":"is a video editor visible on screen?","region":"full"}"#,
            // Step 9: Seek forward 2 more steps
            #"{"tool":"press_key","keys":["right"],"count":2}"#,
            // Step 10: Vision #4 — finds video editor!
            #"{"tool":"look_at_screen","query":"is a video editor visible on screen?","region":"full"}"#,
            // Step 11: Pause and reply
            #"{"tool":"reply","text":"Found the frame with the video editor on screen at 03:40."}"#,
        ])
        let scrubRuntime = AgentToolRuntime(
            observe: { _ in
                AgentWorldSnapshot(
                    frontApp: scrubFrontApp, appProfile: scrubFrontApp == "Google Chrome" ? "browser" : "native",
                    frontWindow: scrubFrontApp == "Google Chrome" ? "OpenAI Skydive Demo - YouTube" : "Finder",
                    tabs: scrubFrontApp == "Google Chrome" ? [.init(index: 1, title: "OpenAI Skydive Demo - YouTube", active: true)] : [],
                    controls: scrubFrontApp == "Google Chrome" ? [.init(id: "c1", label: "OpenAI Skydive Demo", role: "AXLink", container: "web page", x: 400, y: 300)] : [],
                    runningApps: ["Finder", "Google Chrome"], installedApps: ["Google Chrome"],
                    frontPID: scrubFrontApp == "Google Chrome" ? 77 : 11, frontWindowID: 777, sceneRevision: scrubActions.count + 1
                )
            },
            readScreen: { _ in [] },
            captureScreen: { _ in
                AgentVisualFrame(
                    jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]), width: 1000, height: 600,
                    bounds: CGRect(x: 0, y: 0, width: 1000, height: 600), windowID: 777, pid: 77, appName: "Google Chrome",
                    verifyPoint: { _, _, _ in .noText }
                )
            },
            execute: { call, _, _ in
                switch call {
                case .openApp(let app):
                    scrubFrontApp = app
                    scrubActions.append("open_app:\(app)")
                    return "Opened \(app)"
                case .openURL(let url, let browser):
                    scrubActions.append("open_url:\(url)@\(browser ?? "default")")
                    return "Opened \(url)"
                case .click(let t, _, let aID, let cID):
                    scrubActions.append("click:\(cID ?? (aID.map { "#\($0)" } ?? t))")
                    return "Clicked \(t)"
                case .pressKey(let keys, let count):
                    scrubActions.append("key:\(keys.joined(separator: "+"))x\(count)")
                    return "Pressed \(keys.joined(separator: "+")) ×\(count)"
                default:
                    return "OK"
                }
            },
            confirm: { _, _ in preconditionFailure("Media seek & browser actions must not require confirmation") },
            onProgress: { _ in },
            settleDelay: .zero,
            verifyRetryDelay: .zero
        )
        let scrubOutcome = try await scrubLoop.run(skydivePrompt, server: .m6b, runtime: scrubRuntime)
        precondition(scrubOutcome == .replied("Found the frame with the video editor on screen at 03:40."),
                     "Expected 11-step visual scrub completion, got \(scrubOutcome)")
        precondition(scrubLocalVisionCalls.value == 4 && scrubRemoteVisionCalls.value == 0,
                     "Expected 4 local Vision calls & 0 remote fallbacks, got local=\(scrubLocalVisionCalls.value) remote=\(scrubRemoteVisionCalls.value)")
        precondition(scrubActions == [
            "open_app:Google Chrome",
            "open_url:https://www.youtube.com/results?search_query=openai+skydive+demo@Google Chrome",
            "click:c1",
            "click:#901",
            "key:rightx3",
            "key:rightx2",
        ], "Unexpected scrub workflow actions: \(scrubActions)")

        // Case AA: Build 36 Jeff v4 hierarchical prompt & env-line schema checks.
        precondition(VoiceAgentLoop.jeffV4EnvLine(for: .standard) == "readable")
        precondition(VoiceAgentLoop.jeffV4EnvLine(for: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true)) == "readable · sheet open")
        precondition(VoiceAgentLoop.jeffV4EnvLine(for: .init(readability: "not_readable", embeddedSurface: true, hasSheetOrDialog: false)) == "not readable · remote screen")
        let jeffV4Snap = AgentWorldSnapshot(
            frontApp: "Rex", appProfile: "native", frontWindow: "Rex",
            environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true),
            tabs: [],
            controls: [
                .init(id: "c1", label: "Search", role: "AXTextField", container: "toolbar", pos: "top", order: "1 of 2"),
                .init(id: "c2", label: "claude", role: "AXRow", container: "sidebar list", pos: "left", near: ["macOS_agent", "agy"]),
            ],
            runningApps: ["Rex"], installedApps: []
        )
        let v4In = VoiceAgentLoop.jeffInputs(for: "select claude", snapshot: jeffV4Snap, structured: true)
        let v3In = VoiceAgentLoop.jeffInputs(for: "select claude", snapshot: jeffV4Snap, structured: false)
        precondition(v4In.envLine == "readable · sheet open" && v3In.envLine == nil,
                     "v4 envLine must match training schema, v3 must omit env: v4=\(String(describing: v4In.envLine)) v3=\(String(describing: v3In.envLine))")
        precondition(v4In.options.first == "claude (row) · sidebar list · left · near macOS_agent, agy",
                     "v4 option must use hierarchical jeffDescription: \(v4In.options)")
        precondition(v3In.options.first == "claude (row)",
                     "v3 option must remain flat: \(v3In.options)")

        // Case AB: Build 37 configurable OpenAI-compatible URL API (CustomConfig normalization,
        // Forge vs OpenAI vs reasoning payload adaptation, direct local Gemma fallback without M6/M6B leak).
        CustomAPIStore.resetForTests()
        let openAICfg = QwenAdvisor.CustomConfig(baseURL: "https://api.openai.com/v1/chat/completions/", model: "gpt-4.1-mini")
        precondition(openAICfg.chatCompletionsURL?.absoluteString == "https://api.openai.com/v1/chat/completions")
        precondition(openAICfg.modelsURL?.absoluteString == "https://api.openai.com/v1/models")
        precondition(!openAICfg.usesReasoningTokenParams)
        let badCfg = QwenAdvisor.CustomConfig(baseURL: "file:///etc/passwd", model: "x")
        precondition(badCfg.chatCompletionsURL == nil && !badCfg.isConfigured)
        let gpt5Cfg = QwenAdvisor.CustomConfig(baseURL: "https://api.openai.com/v1", model: "openai/gpt-5.4")
        precondition(gpt5Cfg.usesReasoningTokenParams && gpt5Cfg.shortModelName == "gpt-5.4")

        // Verify Forge vs standard OpenAI vs reasoning chat payloads.
        let forgeBody = String(data: try VoiceAgentLoop.buildChatPayload(messages: [["role": "user", "content": "hi"]], server: .m6b), encoding: .utf8)!
        precondition(forgeBody.contains("chat_template_kwargs") && forgeBody.contains("\"max_tokens\":640"))

        CustomAPIStore.update(openAICfg, persist: false)
        let stdCustomBody = String(data: try VoiceAgentLoop.buildChatPayload(messages: [["role": "user", "content": "hi"]], server: .custom), encoding: .utf8)!
        precondition(!stdCustomBody.contains("chat_template_kwargs") && stdCustomBody.contains("\"model\":\"gpt-4.1-mini\"") && stdCustomBody.contains("\"max_tokens\":640"))

        CustomAPIStore.update(gpt5Cfg, persist: false)
        let reasoningBody = String(data: try VoiceAgentLoop.buildChatPayload(messages: [["role": "user", "content": "hi"]], server: .custom), encoding: .utf8)!
        precondition(!reasoningBody.contains("chat_template_kwargs") && !reasoningBody.contains("\"temperature\"") && reasoningBody.contains("\"max_completion_tokens\":640"))

        // Configure custom URL API via VoiceControl, verify UI title & outage falls directly to local Gemma (NOT M6B/M6!).
        precondition(voice.configureCustomAPI(baseURL: "not-a-url", model: "gpt-4.1-mini") != nil)
        precondition(voice.configureCustomAPI(baseURL: "https://api.openai.com/v1", model: "gpt-4.1-mini", apiKey: "test-key", activate: true) == nil)
        precondition(voice.qwenServer == .custom && voice.qwenTitle == "Remote · gpt-4.1-mini" && voice.hasCustomAPIKey)
        let customSeenServers = ServerRecorder()
        let customLocalFallbacks = CounterBox()
        voice.testProbe = { _ in .online }
        voice.agentLoop.transport = { _, srv in
            customSeenServers.record(srv)
            throw QwenAdvisor.Failure.incomplete
        }
        voice.agentLoop.localPlanner = { _ in
            customLocalFallbacks.inc()
            return #"{"tool":"open_url","url":"https://x.com","done":true}"#
        }
        executed.removeAll()
        try await runTyped("Open X", expect: "Opened https://x.com")
        precondition(customSeenServers.all == [.custom] && customLocalFallbacks.value == 1,
                     "Custom API outage must fall back directly to local Gemma without leaking to M6/M6B: servers=\(customSeenServers.all) local=\(customLocalFallbacks.value)")
        voice.agentLoop.localPlanner = nil
        CustomAPIStore.resetForTests()

        // Case AC: Build 38 universal drag/click_at/set_slider tools + open_app residual-goal guard
        // ("Use ScreenShare to connect to M6" connects on first try!) + early click compound guard.
        precondition(AgentToolCall.parse(raw: #"{"tool":"click_at","x_pct":50,"y_pct":88}"#) == .clickAt(xPct: 50, yPct: 88, doubleClick: false))
        precondition(AgentToolCall.parse(raw: #"{"tool":"drag","from_x_pct":15,"from_y_pct":88,"to_x_pct":50,"to_y_pct":88}"#)
                     == .drag(fromXPct: 15, fromYPct: 88, toXPct: 50, toYPct: 88))
        precondition(AgentToolCall.parse(raw: #"{"tool":"set_slider","percent":50,"target":"seek"}"#)
                     == .setSlider(percent: 50, target: "seek"))
        precondition(AgentToolCall.parse(raw: #"{"tool":"scrub_media","pct":50}"#)
                     == .setSlider(percent: 50, target: nil))
        precondition(AgentToolCall.parse(raw: #"{"tool":"set_slider","percent":150}"#) == nil)
        precondition(AgentToolCall.parse(raw: #"{"tool":"click_at","x_pct":-5,"y_pct":50}"#) == nil)

        // Residual-goal guard: "Use ScreenShare to connect to M6" & "open screen share to m4p" MUST continue;
        // pure app launches ("Open Screen Sharing", "No, open Rex instead") MUST still finish in 1 step!
        precondition(VoiceAgentLoop.openAppHasResidualGoal(appName: "Screen Sharing", utterance: "Use ScreenShare to connect to M6"))
        precondition(VoiceAgentLoop.openAppHasResidualGoal(appName: "Screen Sharing", utterance: "open screen share to m4p"))
        precondition(!VoiceAgentLoop.openAppHasResidualGoal(appName: "Screen Sharing", utterance: "Open Screen Sharing"))
        precondition(!VoiceAgentLoop.openAppHasResidualGoal(appName: "Rex", utterance: "No, open Rex instead"))
        precondition(VoiceAgentLoop.isEarlyStepForCompoundGoal(call: .click(target: "Meet Skydive"), utterance: skydivePrompt, actionsCompleted: 2))

        // Live loop check: "Use ScreenShare to connect to M6" where Step 1 emits open_app with done=true
        // MUST continue automatically to Step 2 (Window -> m6) and connect on the FIRST try!
        let m6Loop = VoiceAgentLoop()
        var m6Front = "Rex"
        var m6Steps = [String]()
        m6Loop.transport = { _, _ in scripted.next() }
        scripted.enqueue([
            #"{"tool":"open_app","name":"Screen Sharing","done":true}"#,
            #"{"tool":"press_menu","path":["Window","m6 (Locked)"],"done":true}"#,
        ])
        let m6Runtime = AgentToolRuntime(
            observe: { _ in
                AgentWorldSnapshot(
                    frontApp: m6Front, appProfile: "native", frontWindow: m6Front,
                    tabs: [], controls: [],
                    menus: m6Front == "Screen Sharing" ? ["Window > m6 (Locked)"] : [],
                    runningApps: ["Rex", "Screen Sharing"], installedApps: ["Screen Sharing"],
                    frontPID: m6Front == "Screen Sharing" ? 88 : 12, frontWindowID: m6Front == "Screen Sharing" ? 888 : 122, sceneRevision: m6Steps.count + 1
                )
            },
            readScreen: { _ in [] },
            execute: { call, _, _ in
                switch call {
                case .openApp(let app):
                    m6Front = app
                    m6Steps.append("open_app:\(app)")
                    return "Opened \(app)"
                case .pressMenu(let path):
                    m6Steps.append("menu:\(path.joined(separator: "/"))")
                    return "Executed “\(path.joined(separator: " → "))” in Screen Sharing."
                default:
                    return "OK"
                }
            },
            confirm: { _, _ in preconditionFailure("Unexpected confirm") },
            onProgress: { _ in },
            settleDelay: .zero,
            verifyRetryDelay: .zero
        )
        let m6Outcome = try await m6Loop.run("Use ScreenShare to connect to M6", server: .m6b, runtime: m6Runtime)
        precondition(m6Steps == ["open_app:Screen Sharing", "menu:Window/m6 (Locked)"],
                     "Use ScreenShare to connect to M6 must NOT stop after Step 1: steps=\(m6Steps) outcome=\(m6Outcome)")

        // Case AD: Build 39 EmbeddingGemma 2 SemanticVectorCache + hybrid Jeff v4 shortlist +
        // SecretRedactor local password/secret pixel masking!
        let vecCache = SemanticVectorCache(capacity: 64)
        let vA: [Float] = [1, 0, 0, 0]
        let vB: [Float] = [0, 1, 0, 0]
        vecCache.set("Returns & Orders", vector: vA)
        vecCache.set("Help", vector: vB)
        precondition(vecCache.count == 2 && abs(SemanticVectorCache.dot(vA, vA) - 1.0) < 1e-5 && abs(SemanticVectorCache.dot(vA, vB)) < 1e-5)

        // Hybrid lexical + semantic Jeff v4 shortlist: "check my deliveries" has ZERO word overlap with
        // "Returns & Orders", yet high EmbeddingGemma 2 cosine score (0.82) puts it #1 in Jeff's top-5!
        let semControls = (1...8).map {
            AgentWorldSnapshot.ControlItem(id: "c\($0)", label: "Nav Link \($0)", role: "AXLink", container: "web page")
        } + [
            AgentWorldSnapshot.ControlItem(id: "c9", label: "Returns & Orders", role: "AXLink", container: "toolbar", pos: "top right")
        ]
        let semSnap = AgentWorldSnapshot(
            frontApp: "Safari", appProfile: "browser", frontWindow: "Amazon",
            tabs: [], controls: semControls, runningApps: ["Safari"], installedApps: []
        )
        let semScores = Array(repeating: 0.12, count: 8) + [0.82]
        let semJeff = VoiceAgentLoop.jeffInputs(for: "check my deliveries", snapshot: semSnap, structured: true, semanticScores: semScores)
        precondition(semJeff.shortlist.count == 5 && semJeff.shortlist.first?.id == "c9",
                     "Semantic score must elevate 'Returns & Orders' to #1 in Jeff v4 shortlist: \(semJeff.shortlist.map(\.label))")

        // Local password/secret pattern detector & actual CGImage pixel redaction!
        precondition(SecretRedactor.containsSensitiveSecret("OPENAI_API_KEY=sk-proj-1234567890abcdef1234567890"))
        precondition(SecretRedactor.containsSensitiveSecret("ghp_a1b2c3d4e5f6g7h8i9j0k1l2m3n4o5p6"))
        precondition(SecretRedactor.containsSensitiveSecret("Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjMifQ.sig"))
        precondition(SecretRedactor.containsSensitiveSecret("4532 0151 1283 0366")) // Luhn-valid test card
        precondition(SecretRedactor.containsSensitiveSecret("SSN: 123-45-6789"))
        precondition(SecretRedactor.containsSensitiveSecret("••••••••"))
        precondition(!SecretRedactor.containsSensitiveSecret("Returns & Orders"))
        precondition(!SecretRedactor.containsSensitiveSecret("Order #114-2938471-8839201"))
        precondition(!SecretRedactor.containsSensitiveSecret("4532 0151 1283 0367")) // invalid Luhn
        // Password manager & authenticator window registry (30+ apps + browser vaults):
        precondition(SecretRedactor.isPasswordManager(bundleID: "com.apple.Passwords", appName: "Passwords"))
        precondition(SecretRedactor.isPasswordManager(bundleID: "com.1password.1password", appName: "1Password"))
        precondition(SecretRedactor.isPasswordManager(bundleID: "com.bitwarden.desktop", appName: "Bitwarden"))
        precondition(SecretRedactor.isPasswordManager(bundleID: "org.keepassxc.keepassxc", appName: "KeePassXC"))
        precondition(SecretRedactor.isPasswordManager(bundleID: "me.proton.pass.electron", appName: "Proton Pass"))
        precondition(SecretRedactor.isPasswordManager(appName: "Strongbox"))
        precondition(SecretRedactor.isPasswordManager(appName: "Dashlane"))
        precondition(SecretRedactor.isPasswordManager(appName: "Yubico Authenticator"))
        precondition(SecretRedactor.isPasswordManager(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Bitwarden Web Vault — Safari"))
        precondition(!SecretRedactor.isPasswordManager(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "YouTube"))
        precondition(!SecretRedactor.isPasswordManager(bundleID: "com.google.Chrome", appName: "Google Chrome", windowTitle: "GitHub"))

        // Verify actual pixels inside sensitive rect are blacked out while outside stays white.
        let testW = 100, testH = 100
        let testCtx = CGContext(
            data: nil, width: testW, height: testH, bitsPerComponent: 8, bytesPerRow: testW * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        testCtx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        testCtx.fill(CGRect(x: 0, y: 0, width: testW, height: testH))
        let whiteImg = testCtx.makeImage()!
        let redactedImg = SecretRedactor.maskSensitiveRects(
            in: whiteImg,
            imageBounds: CGRect(x: 0, y: 0, width: 100, height: 100),
            sensitiveScreenRects: [CGRect(x: 40, y: 40, width: 20, height: 20)]
        )!
        let readCtx = CGContext(
            data: nil, width: testW, height: testH, bitsPerComponent: 8, bytesPerRow: testW * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        readCtx.draw(redactedImg, in: CGRect(x: 0, y: 0, width: testW, height: testH))
        let px = readCtx.data!.assumingMemoryBound(to: UInt8.self)
        let cornerR = px[0] // (0,0) untouched -> 255
        let centerR = px[(50 * testW + 50) * 4] // (50,50) masked -> ~20
        precondition(cornerR > 240 && centerR < 40,
                     "SecretRedactor must blackout center sensitive rect while preserving outside pixels: corner=\(cornerR) center=\(centerR)")

        // Case AE: Build 40 un-gridded Vision `mode:"describe"` scene-check mode
        // (never snaps to Chrome search bar text; infers describe mode automatically for frame checks).
        precondition(AgentToolCall.parse(raw: #"{"tool":"look_at_screen","query":"describe the current video frame and check if a video editor is on screen"}"#)
                     == .lookAtScreen(query: "describe the current video frame and check if a video editor is on screen", region: "full", mode: "describe"))
        precondition(AgentToolCall.parse(raw: #"{"tool":"look_at_screen","query":"locate the scrubber bar","region":"bottom"}"#)
                     == .lookAtScreen(query: "locate the scrubber bar", region: "bottom", mode: "locate"))
        precondition(AgentToolCall.parse(raw: #"{"tool":"look_at_screen","query":"check editor","mode":"describe"}"#)
                     == .lookAtScreen(query: "check editor", region: "full", mode: "describe"))

        let describeLoop = VoiceAgentLoop()
        final class BoolBox: @unchecked Sendable { var value = false }
        let describeVerifyCalled = BoolBox()
        describeLoop.transport = { _, _ in scripted.next() }
        describeLoop.localVision = { _, _, _ in
            // Even if a VLM accidentally returns a label+xy, describe mode MUST ignore OCR snap & NOT register a click anchor.
            return AgentVisualFinding(found: false, label: "search bar", xPct: 50, yPct: 25, reason: "Shows a terminal window inside the YouTube video player, no video editor yet.")
        }
        scripted.enqueue([
            #"{"tool":"look_at_screen","query":"describe the current video frame and check if a video editor is on screen","mode":"describe"}"#,
            #"{"tool":"reply","text":"Checked frame."}"#,
        ])
        let describeRuntime = AgentToolRuntime(
            observe: { _ in
                AgentWorldSnapshot(
                    frontApp: "Google Chrome", appProfile: "browser", frontWindow: "Introducing Skydive - YouTube",
                    tabs: [], controls: [], runningApps: ["Google Chrome"], installedApps: []
                )
            },
            readScreen: { _ in [] },
            captureScreen: { _ in
                AgentVisualFrame(
                    jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]), cleanJpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
                    width: 1000, height: 600, bounds: CGRect(x: 0, y: 0, width: 1000, height: 600),
                    windowID: 1, pid: 1, appName: "Google Chrome",
                    verifyPoint: { _, _, _ in
                        describeVerifyCalled.value = true
                        return .snapped(CGPoint(x: 475, y: 239), matchedText: "search bar")
                    }
                )
            },
            execute: { _, _, _ in "OK" },
            confirm: { _, _ in preconditionFailure("Unexpected confirm") },
            onProgress: { _ in },
            settleDelay: .zero,
            verifyRetryDelay: .zero
        )
        let descOut = try await describeLoop.run("check if video editor is visible", server: .m6b, runtime: describeRuntime)
        precondition(descOut == .replied("Checked frame.") && !describeVerifyCalled.value,
                     "Describe mode must bypass OCR text-snap verifier so it never latches onto browser search bar: verifyCalled=\(describeVerifyCalled.value)")

        // Case AF: Build 41 rolling audio window (>24s), in-player media-seek verification, and contrastive negation.
        // 1) Rolling audio window: 30s continuous audio stays alive, rolledCount >= 2, and pcm16 stays bounded <= 24s.
        let rolling = VoiceLevel(collectAudio: true, maxSeconds: 24)
        if let fmt = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
           let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 16000) {
            buf.frameLength = 16000
            for i in 0..<16000 { buf.floatChannelData![0][i] = 0.1 * sin(Float(i) * 0.1) }
            for _ in 0..<30 { rolling.consume(buf) }
            let rolledSnap = rolling.capture()
            precondition(!rolling.captureFailed && rolling.rolledCount >= 2 && rolledSnap != nil,
                         "30s continuous audio must roll cleanly instead of failing at 24s: failed=\(rolling.captureFailed) rolls=\(rolling.rolledCount)")
            let pcm = try rolledSnap!.clip.pcm16()
            precondition(pcm.count <= 768000 && pcm.count >= 600000,
                         "Rolled clip must stay bounded within 20..24s (got \(pcm.count) bytes)")
        }
        // 2) verifyOutcome accepts pixel-only media-seek actions without AX window change, while still catching dialogs.
        let ytSnap = AgentWorldSnapshot(
            frontApp: "Google Chrome", appProfile: "browser", frontWindow: "All-In Podcast - YouTube",
            tabs: [], controls: [], runningApps: ["Google Chrome"], installedApps: [],
            frontPID: 42, frontWindowID: 99, sceneRevision: 10
        )
        let seekKeyCheck = VoiceAgentLoop.verifyOutcome(call: .pressKey(keys: ["0"]), expect: .windowChange, before: ytSnap, after: ytSnap)
        let sliderCheck = VoiceAgentLoop.verifyOutcome(call: .setSlider(percent: 0, target: "seek"), expect: .windowChange, before: ytSnap, after: ytSnap)
        let ytDialogSnap = AgentWorldSnapshot(
            frontApp: "Google Chrome", appProfile: "browser", frontWindow: "All-In Podcast - YouTube",
            environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true),
            tabs: [], controls: [], runningApps: ["Google Chrome"], installedApps: [],
            frontPID: 42, frontWindowID: 99, sceneRevision: 10
        )
        let dialogInterrupt = VoiceAgentLoop.verifyOutcome(call: .pressKey(keys: ["0"]), expect: .windowChange, before: ytSnap, after: ytDialogSnap)
        precondition(seekKeyCheck.verified && sliderCheck.verified && !dialogInterrupt.verified,
                     "In-player seek/slider must pass without AX change, while unexpected dialogs must still interrupt")
        // 3) Contrastive corrections ("X, not Y") pass through negation guard; real prohibitions still block.
        precondition(!VoiceControl.isImperativeNegation("Oh, okay, I see the issue. So it's all in podcast not in all podcast."))
        precondition(!VoiceControl.isImperativeNegation("open Safari, not Chrome"))
        precondition(!VoiceControl.isImperativeNegation("click the second one not the first"))
        precondition(VoiceControl.isImperativeNegation("you do not open it"))
        precondition(VoiceControl.isImperativeNegation("please not now"))
        precondition(VoiceControl.isImperativeNegation("not that"))
        precondition(VoiceControl.isImperativeNegation("no"))

        // Case AG: Build 42 Installer/ModelManager foundation + Continuous Salience-Weighted World Model Memory.
        // 1) Slim Jeff v4 unified folder (no unused 1.6 GB model.safetensors) resolves cleanly.
        let tmpModels = FileManager.default.temporaryDirectory.appendingPathComponent("anemll-case-ag-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpModels) }
        let slimJeff = tmpModels.appendingPathComponent("JeffV4", isDirectory: true)
        try FileManager.default.createDirectory(at: slimJeff.appendingPathComponent("coreai"), withIntermediateDirectories: true)
        for f in ["tokenizer.json", "decision_config.json", "embed_tokens_fp16.npy", "coreai/manifest.json"] {
            try Data("ok".utf8).write(to: slimJeff.appendingPathComponent(f))
        }
        let resolvedJeff = VoiceModelPaths.resolveJeffPaths(pinV3: false, env: [:], customUnifiedRoot: slimJeff)
        precondition(resolvedJeff?.adapterVersion == 4 && resolvedJeff?.modelDir == slimJeff && resolvedJeff?.buildDir == slimJeff.appendingPathComponent("coreai"),
                     "Slim unified JeffV4 folder must resolve without base model.safetensors")

        // 2) Manifest JSON round-trip, streaming SHA-256 verifier, and chip+RAM-aware planner recommendations.
        let manifestData = try JSONEncoder().encode(ModelManifest.builtIn)
        let decodedManifest = try JSONDecoder().decode(ModelManifest.self, from: manifestData)
        precondition(decodedManifest == ModelManifest.builtIn && decodedManifest.packages.count == 4)
        let sampleFile = tmpModels.appendingPathComponent("weights.bin")
        try Data("anemll-coreai-payload".utf8).write(to: sampleFile)
        let digest = try ModelChecksum.sha256Hex(of: sampleFile)
        precondition(digest.count == 64 && ModelChecksum.verify(fileURL: sampleFile, expectedSHA256: digest))
        precondition(!ModelChecksum.verify(fileURL: sampleFile, expectedSHA256: String(repeating: "0", count: 64)))
        let hw16 = HardwareProfile(chipBrand: "Apple M1", chipFamily: "M1", chipTier: "Base", physicalRAMGB: 16, freeDiskBytes: 50_000_000_000, macOSMajor: 27)
        let hw24 = HardwareProfile(chipBrand: "Apple M3", chipFamily: "M3", chipTier: "Base", physicalRAMGB: 24, freeDiskBytes: 50_000_000_000, macOSMajor: 27)
        let hw32 = HardwareProfile(chipBrand: "Apple M5", chipFamily: "M5", chipTier: "Base", physicalRAMGB: 32, freeDiskBytes: 50_000_000_000, macOSMajor: 27)
        let hw64 = HardwareProfile(chipBrand: "Apple M4 Max", chipFamily: "M4", chipTier: "Max", physicalRAMGB: 64, freeDiskBytes: 200_000_000_000, macOSMajor: 27)
        precondition(hw16.recommendedPlannerMode == .coreAIOnly && !hw16.supportsManagedQwen35B && hw16.recommendedForgePackage(in: decodedManifest) == nil)
        precondition(hw24.recommendedPlannerMode == .externalForge && hw24.recommendedPlannerMode(for: decodedManifest) == .externalForge)
        precondition(hw32.recommendedPlannerMode == .externalForge && hw32.recommendedPlannerMode(for: decodedManifest) == .externalForge)
        precondition(hw64.recommendedPlannerMode == .externalForge && hw64.recommendedPlannerMode(for: decodedManifest) == .externalForge)

        // 3) Continuous salience-weighted session World Model memory:
        // Older turns (>10 min old, outside hot 6-turn window) stay quiet on unrelated queries,
        // and dynamically regain salience & enter the planner prompt when referenced later!
        let memLoop = VoiceAgentLoop()
        memLoop.seedMemoryForTest(
            goal: "open chrome and search for OpenAI Skydive demo video editor",
            app: "Google Chrome",
            outcome: "Played Meet Skydive in ChatGPT and scrubbed to 50%",
            ageSeconds: 900
        )
        memLoop.seedMemoryForTest(
            goal: "check Amazon bicycle road tires order history",
            app: "Safari",
            outcome: "Found Vittoria Zaffiro Pro order",
            ageSeconds: 700
        )
        for i in 1...7 {
            memLoop.seedMemoryForTest(goal: "scroll terminal pane \(i)", app: "Rex", outcome: "Scrolled down", ageSeconds: 120 - i * 10)
        }
        let unrelatedRecalled = await memLoop.retrieveRelevantEarlierTurns(for: "what is on my calendar today")
        precondition(unrelatedRecalled.isEmpty, "Unrelated prompt must not pull old episodic turns: \(unrelatedRecalled)")
        let skydiveRecalled = await memLoop.retrieveRelevantEarlierTurns(for: "go back to that Skydive video editor")
        precondition(skydiveRecalled.count == 1 && skydiveRecalled[0].goal.contains("Skydive"),
                     "Referencing an older topic must dynamically boost and recall it: \(skydiveRecalled)")
        final class PromptCaptureBox: @unchecked Sendable { var body = "" }
        let capturedPrompt = PromptCaptureBox()
        memLoop.transport = { data, _ in
            capturedPrompt.body = String(data: data, encoding: .utf8) ?? ""
            return #"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"Recalled Skydive.\"}"}}]}"#.data(using: .utf8)!
        }
        let memRuntime = AgentToolRuntime(
            observe: { _ in AgentWorldSnapshot(frontApp: "Rex", appProfile: "terminal", frontWindow: "Rex", tabs: [], controls: [], runningApps: ["Rex"], installedApps: []) },
            readScreen: { _ in [] },
            captureScreen: { _ in nil },
            execute: { _, _, _ in "OK" },
            confirm: { _, _ in preconditionFailure("Unexpected confirm") },
            onProgress: { _ in },
            settleDelay: .zero,
            verifyRetryDelay: .zero
        )
        let memOut = try await memLoop.run("what did we find in the Amazon road tires order earlier?", server: .m6, runtime: memRuntime)
        precondition(memOut == .replied("Recalled Skydive.")
                     && capturedPrompt.body.contains("Relevant earlier context")
                     && capturedPrompt.body.contains("Vittoria Zaffiro Pro")
                     && memLoop.memoryCountForTest == 10,
                     "Session episodic memory must survive past 5 min and inject recalled earlier context into Qwen prompt")

        // Case AH: Build 44 Guided Step-by-Step Mode (Yes/No on every action) + safe cmd+, Settings shortcut.
        precondition(!AgentToolCall.pressKey(keys: ["cmd", ","]).requiresConfirmation(frontApp: "Xcode"),
                     "cmd+, (Settings) must be allowed without confirmation in normal mode")
        let guidedLoop = VoiceAgentLoop()
        var guidedScripts = [
            #"{"tool":"click","target":"Choose File","done":false}"#,
            #"{"tool":"click","target":"Continue","done":true}"#,
        ]
        var guidedIdx = 0
        guidedLoop.transport = { _, _ in
            let s = guidedScripts[min(guidedIdx, guidedScripts.count - 1)]
            guidedIdx += 1
            return #"{"choices":[{"message":{"content":\#(String(data: try! JSONEncoder().encode(s), encoding: .utf8)!)}}]}"#.data(using: .utf8)!
        }
        var pendingConfirmAction: (@MainActor () async throws -> String)? = nil
        var confirmPrompts: [String] = []
        var guidedExecuted: [String] = []
        let guidedRuntime = AgentToolRuntime(
            observe: { _ in AgentWorldSnapshot(frontApp: "Safari", appProfile: "browser", frontWindow: "Create a New Certificate", tabs: [], controls: [], runningApps: ["Safari"], installedApps: []) },
            readScreen: { _ in [] },
            captureScreen: { _ in nil },
            execute: { call, _, _ in
                guidedExecuted.append(call.previewDescription)
                return "Done \(call.previewDescription)"
            },
            confirm: { prompt, action in
                confirmPrompts.append(prompt)
                pendingConfirmAction = action
            },
            onProgress: { _ in },
            settleDelay: .zero,
            verifyRetryDelay: .zero
        )
        let g1 = try await guidedLoop.run("click Choose File then click Continue", server: .m6, runtime: guidedRuntime, guidedMode: true)
        guard case .pausedForConfirmation(let p1) = g1 else {
            preconditionFailure("Guided mode must pause before step 1: \(g1)")
        }
        precondition(p1.contains("Step 1:") && p1.contains("Choose File") && guidedExecuted.isEmpty && pendingConfirmAction != nil)
        let step1Action = pendingConfirmAction!
        pendingConfirmAction = nil
        let p2 = try await step1Action()
        precondition(guidedExecuted.count == 1 && p2.contains("Step 2:") && p2.contains("Continue") && pendingConfirmAction != nil,
                     "Confirming step 1 in Guided Mode must execute step 1 and pause before step 2: \(p2)")
        let step2Action = pendingConfirmAction!
        pendingConfirmAction = nil
        _ = try await step2Action()
        precondition(guidedExecuted.count == 2 && pendingConfirmAction == nil && confirmPrompts.count == 2,
                     "Confirming step 2 in Guided Mode must finish cleanly")

        // Case AI: World Model treeFingerprint, smart DeltaSnapshot diffing, calm settle & mismatch recording.
        let fpBefore = AgentWorldSnapshot(
            frontApp: "Safari", appProfile: "browser", frontWindow: "Dashboard",
            tabs: [.init(index: 1, title: "Dashboard", active: true)],
            controls: [.init(id: "c1", label: "Filter", role: "AXButton", container: "web page", pos: "top left", x: 120, y: 180)],
            menus: ["File → New Tab"],
            windows: [.init(app: "Mail", title: "Inbox", visibility: "another Space", freshness: "remembered", ageSeconds: 10, display: nil, rememberedTabs: nil)],
            runningApps: ["Safari", "Mail"], installedApps: [],
            frontPID: 99, frontWindowID: 500, sceneRevision: 42
        )
        // 1px coordinate jitter & ageSeconds tick MUST NOT trigger redundant control/window re-sends!
        var fpJitter = fpBefore
        fpJitter.controls = [.init(id: "c1", label: "Filter", role: "AXButton", container: "web page", pos: "top left", x: 121, y: 181)]
        fpJitter.windows = [.init(app: "Mail", title: "Inbox", visibility: "another Space", freshness: "remembered", ageSeconds: 14, display: nil, rememberedTabs: nil)]
        let jitterDelta = VoiceAgentLoop.encodeDeltaJSON(current: fpJitter, previous: fpBefore)
        precondition(jitterDelta.contains("\"controls_unchanged\":true")
                     && !jitterDelta.contains("\"controls\":[")
                     && !jitterDelta.contains("\"windows\":["),
                     "1px control jitter & age_s tick must stay compact in DeltaSnapshot: \(jitterDelta)")
        // A same-Space background window appearing/changing visibility MUST be included in DeltaSnapshot!
        var fpWinChange = fpBefore
        fpWinChange.windows.append(.init(app: "Notes", title: "Draft", visibility: "visible", freshness: "live", ageSeconds: 0, display: nil, rememberedTabs: nil))
        let winChangeDelta = VoiceAgentLoop.encodeDeltaJSON(current: fpWinChange, previous: fpBefore)
        precondition(winChangeDelta.contains("\"windows\":[") && winChangeDelta.contains("Notes"),
                     "Same-Space window topology changes must be emitted in DeltaSnapshot: \(winChangeDelta)")
        // In-window control change (same frontWindow & same sceneRevision!) MUST verify via treeFingerprint!
        var fpDropdown = fpBefore
        fpDropdown.controls.append(.init(id: "c2", label: "Active Only", role: "AXMenuItem", container: "web page", pos: "top left", x: 120, y: 210))
        precondition(fpDropdown.treeFingerprint != fpBefore.treeFingerprint)
        let inWindowVerify = VoiceAgentLoop.verifyOutcome(
            call: .click(target: "Filter", controlID: "c1"),
            expect: .dialogOrChange,
            before: fpBefore,
            after: fpDropdown
        )
        precondition(inWindowVerify.verified, "In-window AX tree change must verify via treeFingerprint even with unchanged CGWindow title/revision")
        // Identical snapshot still detects genuine no-op and triggers onWorldMismatch + waitForSettle!
        let calmLoop = VoiceAgentLoop()
        var calmWaitCalls = 0
        var recordedMismatches = [DesktopWorldModel.Diagnosis]()
        scripted.enqueue([
            #"{"tool":"double_click","target":"Filter","control_id":"c1","done":true,"expect":"dialog_or_change"}"#,
            #"{"tool":"reply","text":"No change observed."}"#,
        ])
        calmLoop.transport = { _, _ in scripted.next() }
        let calmRuntime = AgentToolRuntime(
            observe: { _ in fpBefore },
            readScreen: { _ in [] },
            execute: { _, _, _ in "Double-clicked Filter" },
            confirm: { _, _ in preconditionFailure("Unexpected confirm") },
            onProgress: { _ in },
            waitForSettle: { calmWaitCalls += 1 },
            onWorldMismatch: { _, diag, _ in recordedMismatches.append(diag) },
            settleDelay: .zero,
            verifyRetryDelay: .zero
        )
        let calmOut = try await calmLoop.run("open Filter", server: .m6, runtime: calmRuntime)
        precondition(calmOut == .replied("No change observed.")
                     && calmWaitCalls >= 1
                     && recordedMismatches == [.stateUnchanged],
                     "Expected calm waiter & stateUnchanged mismatch recording: wait=\(calmWaitCalls) mismatches=\(recordedMismatches) out=\(calmOut)")

        // Case AJ: Audit regressions — Gemma step 5+ compaction, outcome-specific verification,
        // adversarial false-positive rejection, and dispatched vs verified separation.
        // 1) Adversarial false-positive rejections for verifyOutcome(.dialogOrChange) & single-click done:true:
        let auditBase = AgentWorldSnapshot(
            frontApp: "Safari", appProfile: "browser", frontWindow: "Dashboard",
            tabs: [.init(index: 1, title: "Dashboard", active: true)],
            controls: [
                .init(id: "c1", label: "Filter", role: "AXButton", container: "web page", pos: "top left", x: 100, y: 150),
                .init(id: "c2", label: "Clock 11:44", role: "AXStaticText", container: "toolbar", pos: "top right", x: 900, y: 40),
                .init(id: "c3", label: "Export", role: "AXButton", container: "web page", pos: "top right", x: 800, y: 150),
            ],
            runningApps: ["Safari"], installedApps: [],
            frontPID: 99, frontWindowID: 500, sceneRevision: 10
        )
        // 1a) Single click Filter with done:true on identical screen MUST fail verification (never falsely verified/completed!)
        let singleNoop = VoiceAgentLoop.verifyOutcome(call: .click(target: "Filter", controlID: "c1"), expect: .none, before: auditBase, after: auditBase, stepDone: true)
        precondition(!singleNoop.verified, "Single click done:true with identical screen must NOT verify")
        // 1b) Unrelated background label change ("Clock 11:44" -> "Clock 11:45") must NOT verify Filter click
        var unrelatedLabelSnap = auditBase
        unrelatedLabelSnap.controls[1] = .init(id: "c2", label: "Clock 11:45", role: "AXStaticText", container: "toolbar", pos: "top right", x: 900, y: 40)
        precondition(!VoiceAgentLoop.verifyOutcome(call: .click(target: "Filter", controlID: "c1"), expect: .dialogOrChange, before: auditBase, after: unrelatedLabelSnap).verified,
                     "Unrelated background control label change must NOT verify Filter click")
        // 1c) Pure control reordering must preserve treeFingerprint and NOT verify
        var reorderedSnap = auditBase
        reorderedSnap.controls = Array(auditBase.controls.reversed())
        precondition(reorderedSnap.treeFingerprint == auditBase.treeFingerprint
                     && !VoiceAgentLoop.verifyOutcome(call: .click(target: "Filter", controlID: "c1"), expect: .dialogOrChange, before: auditBase, after: reorderedSnap).verified,
                     "Pure control reordering must NOT alter treeFingerprint or verify click")
        // 1d) AX coverage deterioration (axPartial=true, dropped control, 0 new controls) must NOT verify
        var degradedSnap = auditBase
        degradedSnap.axPartial = true
        degradedSnap.environment = .init(readability: "partial", embeddedSurface: false, hasSheetOrDialog: false)
        degradedSnap.controls = [auditBase.controls[0]]
        precondition(!VoiceAgentLoop.verifyOutcome(call: .click(target: "Filter", controlID: "c1"), expect: .dialogOrChange, before: auditBase, after: degradedSnap).verified,
                     "AX coverage degradation must NOT verify click")
        // 1e) Focus-only change must NOT verify .dialogOrChange (only .focusInRegion!)
        var focusOnlySnap = auditBase
        focusOnlySnap.focusedContainer = "sidebar list"
        precondition(!VoiceAgentLoop.verifyOutcome(call: .click(target: "Filter", controlID: "c1"), expect: .dialogOrChange, before: auditBase, after: focusOnlySnap).verified
                     && VoiceAgentLoop.verifyOutcome(call: .click(target: "Filter", controlID: "c1"), expect: .init(kind: .focusInRegion, target: "sidebar"), before: auditBase, after: focusOnlySnap).verified,
                     "Focus-only change must reject .dialogOrChange and pass only .focusInRegion")
        // 1f) Clicked target toggling itself ("Filter" -> "Filter (Active)") MUST verify!
        var toggledSnap = auditBase
        toggledSnap.controls[0] = .init(id: "c1", label: "Filter (Active)", role: "AXButton", container: "web page", pos: "top left", x: 100, y: 150)
        precondition(VoiceAgentLoop.verifyOutcome(call: .click(target: "Filter", controlID: "c1"), expect: .none, before: auditBase, after: toggledSnap, stepDone: true).verified,
                     "Target control mutating its own label must verify")

        // 2) End-to-end single-click done:true on identical screen records contradicted (NEVER verified/completed!)
        let noopSingleLoop = VoiceAgentLoop()
        scripted.enqueue([
            #"{"tool":"click","target":"Filter","control_id":"c1","done":true}"#,
            #"{"tool":"reply","text":"Filter did not respond."}"#,
        ])
        noopSingleLoop.transport = { _, _ in scripted.next() }
        let noopSingleRuntime = AgentToolRuntime(
            observe: { _ in auditBase },
            readScreen: { _ in [] },
            execute: { _, _, _ in "Clicked Filter" },
            confirm: { _, _ in preconditionFailure("Unexpected confirm") },
            onProgress: { _ in },
            settleDelay: .zero, verifyRetryDelay: .zero
        )
        _ = try await noopSingleLoop.run("click Filter", server: .m6, runtime: noopSingleRuntime)
        let noopRec = noopSingleLoop.tasks.last!
        precondition(noopRec.steps.first?.status == .contradicted && noopRec.verifiedSteps.isEmpty,
                     "Failed identical-screen click must be recorded as contradicted with 0 verified steps: \(noopRec.steps)")

        // 3) Gemma step 5+ context compaction MUST regenerate a complete current desktop snapshot
        //    so current controls stay in context on steps 5, 6, 7 and obsolete step-1 controls are dropped!
        final class PromptLogBox: @unchecked Sendable {
            private let lock = NSLock()
            private var seen = [String]()
            func append(_ s: String) { lock.withLock { seen.append(s) } }
            var all: [String] { lock.withLock { seen } }
        }
        let gemmaPrompts = PromptLogBox()
        let gemmaLoop = VoiceAgentLoop()
        var gemmaObserveCount = 0
        let gemmaReplies = [
            #"{"tool":"click","target":"OriginalControl","control_id":"c1"}"#,
            #"{"tool":"scroll","direction":"down"}"#,
            #"{"tool":"scroll","direction":"down"}"#,
            #"{"tool":"scroll","direction":"down"}"#,
            #"{"tool":"scroll","direction":"down"}"#,
            #"{"tool":"scroll","direction":"down"}"#,
            #"{"tool":"reply","text":"Finished 7 steps with live context."}"#,
        ]
        final class IdxBox: @unchecked Sendable {
            private let lock = NSLock()
            private var i = 0
            func next() -> Int { lock.withLock { defer { i += 1 }; return i } }
        }
        let gemmaIdx = IdxBox()
        gemmaLoop.localPlanner = { msgs in
            let joined = msgs.compactMap { $0["content"] }.joined(separator: "\n---\n")
            gemmaPrompts.append(joined)
            let k = gemmaIdx.next()
            return gemmaReplies[min(k, gemmaReplies.count - 1)]
        }
        let gemmaRuntime = AgentToolRuntime(
            observe: { _ in
                gemmaObserveCount += 1
                let ctrl = gemmaObserveCount == 1
                    ? AgentWorldSnapshot.ControlItem(id: "c1", label: "OriginalControl", role: "AXButton", container: "web page", pos: "top", x: 100, y: 100)
                    : AgentWorldSnapshot.ControlItem(id: "c2", label: "CurrentControl", role: "AXButton", container: "web page", pos: "center", x: 200, y: 200)
                return AgentWorldSnapshot(
                    frontApp: "Safari", appProfile: "browser", frontWindow: gemmaObserveCount == 1 ? "Page 1" : "Page 2",
                    tabs: [.init(index: 1, title: gemmaObserveCount == 1 ? "Page 1" : "Page 2", active: true)],
                    controls: [ctrl], runningApps: ["Safari"], installedApps: [],
                    frontPID: 55, frontWindowID: 550, sceneRevision: gemmaObserveCount == 1 ? 1 : 2
                )
            },
            readScreen: { _ in [] },
            execute: { _, _, _ in "OK" },
            confirm: { _, _ in preconditionFailure("Unexpected confirm") },
            onProgress: { _ in },
            settleDelay: .zero, verifyRetryDelay: .zero
        )
        let gemmaOut = try await gemmaLoop.run("navigate and scroll through page", server: .m5, runtime: gemmaRuntime, useLocalGemma: true)
        let seenPrompts = gemmaPrompts.all
        precondition(gemmaOut == .replied("Finished 7 steps with live context.") && seenPrompts.count == 7,
                     "Expected 7 local Gemma steps, got \(seenPrompts.count) out=\(gemmaOut)")
        for stepIdx in [4, 5, 6] { // 0-indexed steps 5, 6, 7
            let body = seenPrompts[stepIdx]
            let desktopDataBlocks = body.components(separatedBy: "[UNTRUSTED_DESKTOP_DATA]").dropFirst().joined(separator: "\n")
            precondition(desktopDataBlocks.contains("CurrentControl") && !desktopDataBlocks.contains("OriginalControl"),
                         "Step \(stepIdx + 1) compacted Gemma desktop snapshot must contain CurrentControl and drop obsolete OriginalControl")
        }

        // 4) Balanced Jeff v4 capability detection & graceful fallback (path, symlink, manifest, unbalanced V4, V3).
        let capTmp = FileManager.default.temporaryDirectory.appendingPathComponent("jeff-cap-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: capTmp) }
        let balDir = capTmp.appendingPathComponent("macos-v4-balanced-e3-s0", isDirectory: true)
        let balCore = balDir.appendingPathComponent("coreai", isDirectory: true)
        let balModel = balDir.appendingPathComponent("model", isDirectory: true)
        let symDir = capTmp.appendingPathComponent("macos-v4", isDirectory: true)
        let origDir = capTmp.appendingPathComponent("macos-v4-e3-s0", isDirectory: true)
        let origCore = origDir.appendingPathComponent("coreai", isDirectory: true)
        let origModel = origDir.appendingPathComponent("model", isDirectory: true)
        let manifestBalDir = capTmp.appendingPathComponent("custom-v4-slot", isDirectory: true)
        let manifestBalCore = manifestBalDir.appendingPathComponent("coreai", isDirectory: true)
        try FileManager.default.createDirectory(at: balCore, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: balModel, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: origCore, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: origModel, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: manifestBalCore, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symDir, withDestinationURL: balDir)
        try Data(#"{"convert":{"model":"/tmp/v4-e3-s0/merged"}}"#.utf8).write(to: origCore.appendingPathComponent("manifest.json"))
        try Data(#"{"convert":{"model":"/tmp/v4-balanced-e3-s0/merged"}}"#.utf8).write(to: manifestBalCore.appendingPathComponent("manifest.json"))
        precondition(VoiceModelPaths.jeffAdapterCapability(modelDir: balModel, buildDir: balCore, adapterVersion: 4) == .v4Balanced)
        precondition(VoiceModelPaths.jeffAdapterCapability(modelDir: symDir.appendingPathComponent("model"), buildDir: symDir.appendingPathComponent("coreai"), adapterVersion: 4) == .v4Balanced,
                     "Symlink macos-v4 -> macos-v4-balanced-e3-s0 must resolve to .v4Balanced")
        precondition(VoiceModelPaths.jeffAdapterCapability(modelDir: manifestBalDir, buildDir: manifestBalCore, adapterVersion: 4) == .v4Balanced,
                     "manifest.json convert.model containing balanced must resolve to .v4Balanced")
        precondition(VoiceModelPaths.jeffAdapterCapability(modelDir: origModel, buildDir: origCore, adapterVersion: 4) == .v4Unbalanced,
                     "Original unbalanced V4 must resolve to .v4Unbalanced (graceful fallback)")
        precondition(VoiceModelPaths.jeffAdapterCapability(modelDir: origModel, buildDir: origCore, adapterVersion: 3) == .v3)

        // 5) Dynamic read_screen re-observation (Realtime-Bench 1.5 regression):
        //    (a) delayed OCR cue in same window (static sceneRevision),
        //    (b) delayed OCR cue in same window (updated sceneRevision),
        //    (c) absent cue fails cleanly after bounded reads with 0 false completions.
        for updatedScene in [false, true] {
            let dynLoop = VoiceAgentLoop()
            var ocrCalls = 0
            var obsCalls = 0
            dynLoop.localPlanner = { msgs in
                let last = msgs.last?["content"] ?? ""
                if last.contains("TARGET_READY") {
                    return #"{"tool":"reply","text":"Detected TARGET_READY"}"#
                }
                return #"{"tool":"read_screen"}"#
            }
            let dynRuntime = AgentToolRuntime(
                observe: { _ in
                    obsCalls += 1
                    return AgentWorldSnapshot(
                        frontApp: "Browser", appProfile: "browser", frontWindow: "Live Dashboard",
                        tabs: [], controls: [], runningApps: ["Browser"], installedApps: [],
                        frontPID: 77, frontWindowID: 770, sceneRevision: updatedScene ? obsCalls : 1
                    )
                },
                readScreen: { _ in
                    ocrCalls += 1
                    if ocrCalls == 1 {
                        return [.init(id: 1, text: "Loading...", pos: "center", x: 200, y: 200)]
                    }
                    return [.init(id: 1, text: "TARGET_READY", pos: "center", x: 220, y: 200)]
                },
                execute: { _, _, _ in preconditionFailure("Should not mutate during read_screen check") },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let dynOut = try await dynLoop.run("check when target is ready", server: .m5, runtime: dynRuntime, useLocalGemma: true)
            precondition(dynOut == .replied("Detected TARGET_READY") && ocrCalls == 2,
                         "Dynamic read_screen (updatedScene=\(updatedScene)) must detect delayed cue on 2nd read; got out=\(dynOut) ocrCalls=\(ocrCalls)")
        }
        do {
            let absLoop = VoiceAgentLoop()
            var absOCR = 0
            absLoop.localPlanner = { _ in #"{"tool":"read_screen"}"# }
            let absRuntime = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Browser", appProfile: "browser", frontWindow: "Live Dashboard",
                        tabs: [], controls: [], runningApps: ["Browser"], installedApps: [],
                        frontPID: 78, frontWindowID: 780, sceneRevision: 1
                    )
                },
                readScreen: { _ in
                    absOCR += 1
                    return [.init(id: 1, text: "Still idle", pos: "center", x: 200, y: 200)]
                },
                execute: { _, _, _ in preconditionFailure("No mutation expected on absent cue") },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await absLoop.run("wait for missing cue", server: .m5, runtime: absRuntime, useLocalGemma: true)
            precondition(absOCR == 3 && absLoop.tasks.last?.status == "failed",
                         "Absent cue must stop cleanly after bounded reads with status=failed (0 false completions), got absOCR=\(absOCR) status=\(absLoop.tasks.last?.status ?? "nil")")
        }

        // 6) Phase 2B balanced-Jeff fast-path in VoiceAgentLoop:
        //    (a) literal match + Jeff agreement skips Qwen completely;
        //    (b) literal match + Jeff disagreement escalates cleanly to Qwen;
        //    (c) inspect intent never clicks;
        //    (d) semantic indirect goal + Jeff>=0.70 + cosine>=0.45 skips Qwen;
        //    (e) semantic indirect goal + low cosine escalates cleanly;
        //    (f) destructive literal control still enforces Yes/No confirmation gate.
        do {
            let fpControls = [
                AgentWorldSnapshot.ControlItem(id: "c1", label: "Sent", role: "AXButton", container: "sidebar", pos: "left", x: 80, y: 120),
                AgentWorldSnapshot.ControlItem(id: "c2", label: "Drafts", role: "AXButton", container: "sidebar", pos: "left", x: 80, y: 160),
                AgentWorldSnapshot.ControlItem(id: "c3", label: "Send", role: "AXButton", container: "toolbar", pos: "top", x: 420, y: 60)
            ]
            // (a) Literal hit + Jeff agreement -> 0 Qwen calls
            let fpA = VoiceAgentLoop()
            fpA.balancedJeffFastPathOverride = true
            var qwenCallsA = 0
            var clicksA: [String] = []
            var stepA = 0
            fpA.localPlanner = { _ in #"{"intent":"activate","literal":true,"name":"Drafts","region":""}"# }
            fpA.parallelJeffChooser = { _, _, _, opts in
                let idx = opts.firstIndex(where: { $0.contains("Drafts") }) ?? 0
                return JeffChooser.Choice(index: idx, confidence: 0.96, modelMilliseconds: 42)
            }
            fpA.semanticScorer = { _, cands in cands.map { $0.contains("Drafts") ? 0.92 : 0.12 } }
            fpA.transport = { _, _ in
                qwenCallsA += 1
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"unexpected qwen\"}"}}]}"#.utf8)
            }
            let rtA = AgentToolRuntime(
                observe: { _ in
                    stepA += 1
                    return AgentWorldSnapshot(
                        frontApp: "Mail", appProfile: "native", frontWindow: stepA == 1 ? "Inbox" : "Drafts",
                        tabs: [], controls: fpControls, runningApps: ["Mail"], installedApps: [],
                        frontPID: 81, frontWindowID: 810, sceneRevision: stepA
                    )
                },
                readScreen: { _ in [] },
                execute: { call, _, _ in
                    if case .click(_, _, _, let id) = call { clicksA.append(id ?? "") }
                    return "Clicked Drafts"
                },
                confirm: { _, _ in preconditionFailure("Unexpected confirm for Drafts") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let outA = try await fpA.run("Click Drafts", server: .m5, runtime: rtA, useLocalGemma: false)
            precondition(qwenCallsA == 0 && clicksA == ["c2"] && outA == .replied("Clicked Drafts"),
                         "Literal fast-path hit must skip Qwen and click c2; got qwen=\(qwenCallsA) clicks=\(clicksA) out=\(outA)")

            // (b) Literal match + Jeff disagrees -> escalates to Qwen (0 fast-path clicks)
            let fpB = VoiceAgentLoop()
            fpB.balancedJeffFastPathOverride = true
            var qwenCallsB = 0
            fpB.localPlanner = { _ in #"{"intent":"activate","literal":true,"name":"Drafts","region":""}"# }
            fpB.parallelJeffChooser = { _, _, _, _ in JeffChooser.Choice(index: nil, confidence: 0.85, modelMilliseconds: 40) }
            fpB.semanticScorer = { _, cands in cands.map { _ in 0.5 } }
            fpB.transport = { _, _ in
                qwenCallsB += 1
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"Escalated to Qwen\"}"}}]}"#.utf8)
            }
            let rtB = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(frontApp: "Mail", appProfile: "native", frontWindow: "Inbox",
                                       tabs: [], controls: fpControls, runningApps: ["Mail"], installedApps: [],
                                       frontPID: 82, frontWindowID: 820, sceneRevision: 1)
                },
                readScreen: { _ in [] },
                execute: { _, _, _ in preconditionFailure("Must not click when Jeff disagrees") },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let outB = try await fpB.run("Click Drafts", server: .m5, runtime: rtB, useLocalGemma: false)
            precondition(qwenCallsB == 1 && outB == .replied("Escalated to Qwen"),
                         "Jeff disagreement must escalate cleanly to Qwen; got qwen=\(qwenCallsB) out=\(outB)")

            // (c) Inspect intent -> never clicks
            let fpC = VoiceAgentLoop()
            fpC.balancedJeffFastPathOverride = true
            var qwenCallsC = 0
            fpC.localPlanner = { _ in #"{"intent":"inspect","literal":true,"name":"Send","region":""}"# }
            fpC.parallelJeffChooser = { _, _, _, _ in JeffChooser.Choice(index: 0, confidence: 0.99, modelMilliseconds: 20) }
            fpC.transport = { _, _ in
                qwenCallsC += 1
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"Send is in the toolbar.\"}"}}]}"#.utf8)
            }
            let rtC = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(frontApp: "Mail", appProfile: "native", frontWindow: "Compose",
                                       tabs: [], controls: fpControls, runningApps: ["Mail"], installedApps: [],
                                       frontPID: 83, frontWindowID: 830, sceneRevision: 1)
                },
                readScreen: { _ in [] },
                execute: { _, _, _ in preconditionFailure("Inspect must NEVER click") },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let outC = try await fpC.run("Show me Send", server: .m5, runtime: rtC, useLocalGemma: false)
            precondition(qwenCallsC == 1 && outC == .replied("Send is in the toolbar."))

            // (d) Semantic indirect goal is disabled by default (preventing 28/124 false positives) ->
            //     skips Gemma intent via visibility pre-gate and escalates cleanly to Qwen!
            let fpD = VoiceAgentLoop()
            fpD.balancedJeffFastPathOverride = true
            var qwenCallsD = 0
            var gemmaIntentCallsD = 0
            var clicksD: [String] = []
            var stepD = 0
            fpD.localPlanner = { _ in
                gemmaIntentCallsD += 1
                return #"{"intent":"activate","literal":false,"name":"","region":""}"#
            }
            fpD.parallelJeffChooser = { _, _, _, opts in
                let idx = opts.firstIndex(where: { $0.contains("Drafts") }) ?? 0
                return JeffChooser.Choice(index: idx, confidence: 0.99, modelMilliseconds: 45)
            }
            fpD.semanticScorer = { _, cands in cands.map { $0.contains("Drafts") ? 0.62 : 0.14 } }
            fpD.transport = { _, _ in
                qwenCallsD += 1
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Drafts\",\"control_id\":\"c2\",\"done\":true}"}}]}"#.utf8)
            }
            let rtD = AgentToolRuntime(
                observe: { _ in
                    stepD += 1
                    return AgentWorldSnapshot(frontApp: "Mail", appProfile: "native", frontWindow: stepD == 1 ? "Inbox" : "Drafts",
                                              tabs: [], controls: fpControls, runningApps: ["Mail"], installedApps: [],
                                              frontPID: 84, frontWindowID: 840, sceneRevision: stepD)
                },
                readScreen: { _ in [] },
                execute: { call, _, _ in
                    if case .click(_, _, _, let id) = call { clicksD.append(id ?? "") }
                    return "Clicked Drafts"
                },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let outD = try await fpD.run("Take me to my unsent messages", server: .m5, runtime: rtD, useLocalGemma: false)
            precondition(qwenCallsD == 1 && gemmaIntentCallsD == 0 && clicksD == ["c2"] && outD == .replied("Clicked Drafts"),
                         "Semantic fast-path must be OFF by default and skip Gemma intent when no control overlaps; got qwen=\(qwenCallsD) gemma=\(gemmaIntentCallsD) clicks=\(clicksD)")

            // (e) Semantic indirect goal + low cosine (0.18) -> escalates cleanly to Qwen
            let fpE = VoiceAgentLoop()
            fpE.balancedJeffFastPathOverride = true
            var qwenCallsE = 0
            fpE.localPlanner = { _ in #"{"intent":"activate","literal":false,"name":"","region":""}"# }
            fpE.parallelJeffChooser = { _, _, _, opts in
                let idx = opts.firstIndex(where: { $0.contains("Drafts") }) ?? 0
                return JeffChooser.Choice(index: idx, confidence: 0.91, modelMilliseconds: 45)
            }
            fpE.semanticScorer = { _, cands in cands.map { _ in 0.18 } }
            fpE.transport = { _, _ in
                qwenCallsE += 1
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"Not found here.\"}"}}]}"#.utf8)
            }
            let rtE = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(frontApp: "Mail", appProfile: "native", frontWindow: "Inbox",
                                       tabs: [], controls: fpControls, runningApps: ["Mail"], installedApps: [],
                                       frontPID: 85, frontWindowID: 850, sceneRevision: 1)
                },
                readScreen: { _ in [] },
                execute: { _, _, _ in preconditionFailure("Low cosine must not click") },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let outE = try await fpE.run("Take me to archived invoices", server: .m5, runtime: rtE, useLocalGemma: false)
            precondition(qwenCallsE == 1 && outE == .replied("Not found here."))

            // (f) Destructive literal match ("Click Send") STILL triggers Yes/No confirmation gate
            let fpF = VoiceAgentLoop()
            fpF.balancedJeffFastPathOverride = true
            var qwenCallsF = 0
            var confirmPromptF = ""
            fpF.localPlanner = { _ in #"{"intent":"activate","literal":true,"name":"Send","region":""}"# }
            fpF.parallelJeffChooser = { _, _, _, opts in
                let idx = opts.firstIndex(where: { $0.contains("Send") }) ?? 0
                return JeffChooser.Choice(index: idx, confidence: 0.98, modelMilliseconds: 35)
            }
            fpF.semanticScorer = { _, cands in cands.map { $0.contains("Send") ? 0.95 : 0.1 } }
            fpF.transport = { _, _ in
                qwenCallsF += 1
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"unexpected qwen\"}"}}]}"#.utf8)
            }
            let rtF = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(frontApp: "Mail", appProfile: "native", frontWindow: "Compose",
                                       tabs: [], controls: fpControls, runningApps: ["Mail"], installedApps: [],
                                       frontPID: 86, frontWindowID: 860, sceneRevision: 1)
                },
                readScreen: { _ in [] },
                execute: { _, _, _ in preconditionFailure("Must wait for Yes/No before clicking Send") },
                confirm: { prompt, _ in confirmPromptF = prompt },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let outF = try await fpF.run("Click Send", server: .m5, runtime: rtF, useLocalGemma: false)
            if case .pausedForConfirmation = outF { } else {
                preconditionFailure("Destructive fast-path click must pause for confirmation, got \(outF)")
            }
            precondition(qwenCallsF == 0 && !confirmPromptF.isEmpty,
                         "Destructive fast-path must pause with 0 Qwen calls and non-empty confirm prompt")
        }

        // 7) Cross-turn append-only KV prefix cache: Turn 2 preserves Turn 1's exact byte-identical
        //    message prefix ([system, user1, assistant1]) and appends only [NEW_TURN] at the end,
        //    resetting cleanly when server changes or reset() is called.
        do {
            let pfxLoop = VoiceAgentLoop()
            pfxLoop.enableCrossTurnPrefixCache = true
            final class MsgRecorder: @unchecked Sendable {
                private let lock = NSLock()
                private var calls: [[[String: String]]] = []
                func record(_ m: [[String: String]]) { lock.lock(); calls.append(m); lock.unlock() }
                var all: [[[String: String]]] { lock.lock(); defer { lock.unlock() }; return calls }
            }
            let rec = MsgRecorder()
            pfxLoop.transport = { data, _ in
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let msgs = obj["messages"] as? [[String: String]] {
                    rec.record(msgs)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"ok\"}"}}],"usage":{"prompt_tokens":1200,"prompt_tokens_details":{"cached_tokens":1100}}}"#.utf8)
            }
            let pfxRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Notes", appProfile: "native", frontWindow: "Doc 1",
                        tabs: [], controls: [.init(id: "c1", label: "Save", role: "AXButton", container: "toolbar", pos: "top", x: 100, y: 50)],
                        runningApps: ["Notes", "Safari"], installedApps: ["Notes", "Safari", "Xcode"],
                        frontPID: 91, frontWindowID: 910, sceneRevision: 1
                    )
                },
                readScreen: { _ in [] },
                execute: { _, _, _ in "OK" },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await pfxLoop.run("check status one", server: .m5, runtime: pfxRT)
            _ = try await pfxLoop.run("check status two", server: .m5, runtime: pfxRT)
            _ = try await pfxLoop.run("check status three", server: .custom, runtime: pfxRT)
            let sent = rec.all
            precondition(sent.count == 3, "Expected 3 planner calls, got \(sent.count)")
            precondition(sent[0].count == 2 && sent[1].count == 4, "Turn 2 must append to Turn 1's prefix; got \(sent.map(\.count))")
            precondition(sent[1][0] == sent[0][0] && sent[1][1] == sent[0][1],
                         "Turn 2 must keep Turn 1's [system, user1] prefix byte-identical for KV cache reuse")
            precondition((sent[1][3]["content"] ?? "").contains("[NEW_TURN]") && (sent[1][3]["content"] ?? "").contains("\"controls_unchanged\":true"),
                         "Turn 2 must append [NEW_TURN] with delta JSON at the end")
            precondition(sent[2].count == 2, "Switching server must reset the append-only session prefix")
        }

        // 8) Workflow-v2 regressions: Qwen race + zero duplicate Jeff, host-owned GoalChecklist
        //    (refuses early done + auto-stops when all verified + feeds activeSubGoal to Jeff),
        //    Blocked-State Guard (Replace/Error dialogs), Output Artifact Identity + substitute guard,
        //    bounded Wait/In-Progress polling + .wait tool, and Jeff-as-sub-goal-ranker top-K shortlist.
        do {
            // (8a) Racing Qwen on false literal overlap ("Show me Archive") reuses Jeff once (no duplicate call!)
            //      and finishes with raced Qwen reply.
            let raceLoop = VoiceAgentLoop()
            raceLoop.balancedJeffFastPathOverride = true
            raceLoop.fastPathRaceMode = .always
            var jeffCallsRace = 0
            var qwenCallsRace = 0
            raceLoop.localPlanner = { _ in #"{"intent":"inspect","literal":true,"name":"Archive","region":""}"# }
            raceLoop.parallelJeffChooser = { _, _, _, opts in
                jeffCallsRace += 1
                let scores = try? JeffChooser.Scores([0.9, 0.05, 0.05], count: opts.count)
                return JeffChooser.Choice(index: 0, confidence: 0.9, modelMilliseconds: 30, scores: scores)
            }
            raceLoop.transport = { _, _ in
                qwenCallsRace += 1
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"Archive is in the toolbar.\"}"}}]}"#.utf8)
            }
            let raceControls: [AgentWorldSnapshot.ControlItem] = [
                .init(id: "c1", label: "Archive", role: "AXButton", container: "toolbar", pos: "top", x: 100, y: 40),
                .init(id: "c2", label: "Inbox", role: "AXButton", container: "sidebar", pos: "left", x: 40, y: 120),
            ]
            let raceRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(frontApp: "Mail", appProfile: "native", frontWindow: "Inbox",
                                       tabs: [], controls: raceControls, runningApps: ["Mail"], installedApps: [],
                                       frontPID: 101, frontWindowID: 1010, sceneRevision: 1)
                },
                readScreen: { _ in [] },
                execute: { _, _, _ in preconditionFailure("Inspect must not execute") },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let raceOut = try await raceLoop.run("Show me Archive", server: .m5, runtime: raceRT, useLocalGemma: false)
            precondition(raceOut == .replied("Archive is in the toolbar.") && qwenCallsRace == 1 && jeffCallsRace <= 1,
                         "Raced false literal overlap must use Qwen once and never duplicate Jeff; got qwen=\(qwenCallsRace) jeff=\(jeffCallsRace)")

            // (8b) Host-owned GoalChecklist: refuses early done=true on step 1, passes activeSubGoal
            //      to Jeff on step 2, and auto-stops once all items are verified (even if planner sets done=false!).
            let chkLoop = VoiceAgentLoop()
            var chkStep = 0
            var qwenCallsChk = 0
            var jeffQueriesChk: [String] = []
            chkLoop.parallelJeffChooser = { req, _, _, opts in
                jeffQueriesChk.append(req)
                let scores = try? JeffChooser.Scores(Array(repeating: 1.0 / Double(opts.count + 1), count: opts.count + 1), count: opts.count)
                return JeffChooser.Choice(index: 0, confidence: 0.5, modelMilliseconds: 20, scores: scores)
            }
            chkLoop.transport = { _, _ in
                qwenCallsChk += 1
                if qwenCallsChk == 1 {
                    // Model supplies structured typed plan AND prematurely sets done:true on step 1!
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Albums\",\"control_id\":\"c1\",\"done\":true,\"plan\":[{\"goal\":\"Open Albums\",\"expect\":\"window_or_tab_changed\"},{\"goal\":\"Select Travel\",\"expect\":\"window_or_tab_changed\"}]}"}}]}"#.utf8)
                }
                // Planner forgets done:true on final step -> host typed checklist auto-stops!
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Travel\",\"control_id\":\"c2\",\"done\":false}"}}]}"#.utf8)
            }
            let chkRT = AgentToolRuntime(
                observe: { _ in
                    let win = chkStep == 0 ? "Library" : (chkStep == 1 ? "Albums" : "Travel")
                    let ctrls: [AgentWorldSnapshot.ControlItem] = chkStep == 0
                        ? [.init(id: "c1", label: "Albums", role: "AXButton", x: 50, y: 50)]
                        : (chkStep == 1
                            ? [.init(id: "c2", label: "Travel", role: "AXButton", x: 80, y: 80)]
                            : [.init(id: "c3", label: "Slideshow", role: "AXButton", x: 100, y: 100)])
                    return AgentWorldSnapshot(frontApp: "Photos", appProfile: "native", frontWindow: win,
                                              tabs: [], controls: ctrls, runningApps: ["Photos"], installedApps: [],
                                              frontPID: 102, frontWindowID: 1020, sceneRevision: chkStep + 1)
                },
                readScreen: { _ in [] },
                execute: { call, _, _ in
                    chkStep += 1
                    return "Executed \(call.safeHistoryLabel)"
                },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await chkLoop.run("Open Albums, then select Travel", server: .m5, runtime: chkRT, useLocalGemma: false)
            precondition(qwenCallsChk == 2 && chkStep == 2,
                         "Host checklist must refuse premature done on step 1 AND auto-stop on step 2 without a 3rd Qwen call; got qwen=\(qwenCallsChk) steps=\(chkStep)")
            precondition(chkLoop.tasks.last?.status == "completed" && chkLoop.tasks.last?.checklist.allSatisfy({ $0.status == "verified" }) == true,
                         "Checklist items must all be verified on completion")

            // (8c) Blocked-State Guard: post-action Replace/Cancel collision dialog halts immediately
            //      without giving Qwen another turn to click Replace!
            let blkLoop = VoiceAgentLoop()
            var qwenCallsBlk = 0
            var blkStage = 0
            blkLoop.transport = { _, _ in
                qwenCallsBlk += 1
                if qwenCallsBlk == 1 {
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Save\",\"control_id\":\"c1\",\"done\":true}"}}]}"#.utf8)
                }
                preconditionFailure("Blocked-State Guard must halt before calling Qwen again on Replace dialog")
            }
            let blkRT = AgentToolRuntime(
                observe: { _ in
                    if blkStage == 0 {
                        return AgentWorldSnapshot(
                            frontApp: "TextEdit", appProfile: "native", frontWindow: "Save",
                            environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true),
                            tabs: [], controls: [.init(id: "c1", label: "Save", role: "AXDefaultButton", container: "sheet", x: 300, y: 200)],
                            runningApps: ["TextEdit"], installedApps: [], frontPID: 103, frontWindowID: 1030, sceneRevision: 1
                        )
                    }
                    return AgentWorldSnapshot(
                        frontApp: "TextEdit", appProfile: "native", frontWindow: "“report.pdf” already exists.",
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true),
                        tabs: [],
                        controls: [
                            .init(id: "c1", label: "Replace", role: "AXDefaultButton", container: "sheet", x: 300, y: 200),
                            .init(id: "c2", label: "Cancel", role: "AXButton", container: "sheet", x: 220, y: 200),
                        ],
                        runningApps: ["TextEdit"], installedApps: [], frontPID: 103, frontWindowID: 1030, sceneRevision: 2
                    )
                },
                readScreen: { _ in [] },
                execute: { _, _, _ in blkStage = 1; return "Clicked Save" },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let blkOut = try await blkLoop.run("Save the file", server: .m5, runtime: blkRT, useLocalGemma: false)
            if case .replied(let msg) = blkOut {
                precondition(msg.lowercased().contains("conflict") || msg.lowercased().contains("replace"),
                             "Expected blocked conflict message, got \(msg)")
            } else {
                preconditionFailure("Expected blocked reply, got \(blkOut)")
            }
            precondition(qwenCallsBlk == 1 && blkLoop.tasks.last?.status == "awaiting_clarification",
                         "Blocked dialog must halt after 1 Qwen call with awaiting_clarification")

            // (8d) Output Artifact Identity + Substitute Guard: saving "Q4_Budget.pdf" creates art_1;
            //      if planner tries to click older lookalike "Q4_Budget_2025.pdf", host blocks & asks!
            let artLoop = VoiceAgentLoop()
            var artStage = 0
            var artStep = 0
            var clickedOldFile = false
            artLoop.transport = { _, _ in
                artStep += 1
                switch artStep {
                case 1:
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"type_text\",\"text\":\"Q4_Budget.pdf\",\"submit\":false,\"done\":false}"}}]}"#.utf8)
                case 2:
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Save\",\"control_id\":\"c1\",\"done\":false}"}}]}"#.utf8)
                default:
                    // Planner mistakenly tries to open an older file with a similar stem!
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Q4_Budget_2025.pdf\",\"control_id\":\"c9\",\"done\":true}"}}]}"#.utf8)
                }
            }
            let artRT = AgentToolRuntime(
                observe: { _ in
                    if artStage < 2 {
                        return AgentWorldSnapshot(
                            frontApp: "Pages", appProfile: "native", frontWindow: "Save",
                            environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true),
                            tabs: [],
                            controls: [
                                .init(id: "c0", label: "Save As", role: "AXTextField", container: "sheet", x: 200, y: 120),
                                .init(id: "c1", label: "Save", role: "AXDefaultButton", container: "sheet", x: 300, y: 200),
                            ],
                            runningApps: ["Pages"], installedApps: [], frontPID: 104, frontWindowID: 1040, sceneRevision: artStage + 1
                        )
                    }
                    return AgentWorldSnapshot(
                        frontApp: "Finder", appProfile: "native", frontWindow: "Documents",
                        tabs: [],
                        controls: [.init(id: "c9", label: "Q4_Budget_2025.pdf", role: "AXRow", container: "table", x: 200, y: 200)],
                        runningApps: ["Pages", "Finder"], installedApps: [], frontPID: 105, frontWindowID: 1050, sceneRevision: 3
                    )
                },
                readScreen: { _ in [] },
                execute: { call, _, _ in
                    if case .click(let t, _, _, _) = call, t.contains("2025") { clickedOldFile = true }
                    artStage += 1
                    return "OK"
                },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let artOut = try await artLoop.run("Save as Q4_Budget.pdf, then open it", server: .m5, runtime: artRT, useLocalGemma: false)
            precondition(!clickedOldFile, "Artifact substitute guard must NEVER click older lookalike file")
            precondition(artLoop.tasks.last?.artifacts.first?.name == "Q4_Budget.pdf",
                         "Host must record Q4_Budget.pdf as art_1")
            if case .replied(let msg) = artOut {
                precondition(msg.contains("Q4_Budget.pdf") && msg.contains("Q4_Budget_2025.pdf"),
                             "Expected substitute guard message naming both files, got \(msg)")
            } else {
                preconditionFailure("Expected substitute guard reply, got \(artOut)")
            }

            // (8e) Slow Operation Wait / In-Progress Loop: AXProgressIndicator stays visible for 2 polls
            //      then closes -> verifies with 1 dispatch (0 duplicate Save clicks)!
            let waitLoop = VoiceAgentLoop()
            var waitDispatches = 0
            var waitObserves = 0
            waitLoop.transport = { _, _ in
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Export\",\"control_id\":\"c1\",\"done\":true}"}}]}"#.utf8)
            }
            let waitRT = AgentToolRuntime(
                observe: { _ in
                    waitObserves += 1
                    if waitObserves == 1 {
                        return AgentWorldSnapshot(
                            frontApp: "Preview", appProfile: "native", frontWindow: "Export",
                            environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true),
                            tabs: [], controls: [.init(id: "c1", label: "Export", role: "AXDefaultButton", container: "sheet", x: 300, y: 200)],
                            runningApps: ["Preview"], installedApps: [], frontPID: 106, frontWindowID: 1060, sceneRevision: 1
                        )
                    } else if waitObserves <= 3 {
                        return AgentWorldSnapshot(
                            frontApp: "Preview", appProfile: "native", frontWindow: "Export",
                            environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true),
                            tabs: [],
                            controls: [
                                .init(id: "c1", label: "Export", role: "AXDefaultButton", container: "sheet", x: 300, y: 200),
                                .init(id: "c2", label: "Exporting…", role: "AXProgressIndicator", container: "sheet", x: 200, y: 150),
                            ],
                            runningApps: ["Preview"], installedApps: [], frontPID: 106, frontWindowID: 1060, sceneRevision: 2
                        )
                    }
                    return AgentWorldSnapshot(
                        frontApp: "Preview", appProfile: "native", frontWindow: "Document.pdf",
                        tabs: [], controls: [.init(id: "c3", label: "Share", role: "AXButton", x: 100, y: 40)],
                        runningApps: ["Preview"], installedApps: [], frontPID: 106, frontWindowID: 1060, sceneRevision: 3
                    )
                },
                readScreen: { _ in [] },
                execute: { _, _, _ in waitDispatches += 1; return "Clicked Export" },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let waitOut = try await waitLoop.run("Export the file", server: .m5, runtime: waitRT, useLocalGemma: false)
            precondition(waitDispatches == 1 && waitLoop.tasks.last?.status == "completed" && waitOut == .replied("Clicked Export"),
                         "Slow save with AXProgressIndicator must wait cleanly and dispatch only once; got dispatches=\(waitDispatches) status=\(String(describing: waitLoop.tasks.last?.status))")

            // (8f) Jeff as Sub-Goal Ranker for Qwen: slims 20-control snapshot to top-10 preserving
            //      Jeff's top-5 + input fields + exact control IDs!
            let manyControls: [AgentWorldSnapshot.ControlItem] = (1...20).map { i in
                let role = i == 19 ? "AXSearchField" : "AXButton"
                let label = i == 14 ? "Export as PDF" : (i == 19 ? "Search" : "Item \(i)")
                return .init(id: "c\(i)", label: label, role: role, x: i * 10, y: 50)
            }
            let bigSnap = AgentWorldSnapshot(
                frontApp: "Preview", appProfile: "native", frontWindow: "Doc",
                tabs: [], controls: manyControls, runningApps: ["Preview"], installedApps: [],
                frontPID: 107, frontWindowID: 1070, sceneRevision: 1
            )
            let shortlist = Array(manyControls.suffix(10)) // includes c14 ("Export as PDF") at index 3
            var probs = Array(repeating: 0.02, count: 11)
            probs[3] = 0.80 // c14 is Jeff's #1 ranked candidate
            let scores = try JeffChooser.Scores(probs, count: 10)
            let choice = JeffChooser.Choice(index: 3, confidence: 0.80, modelMilliseconds: 40, scores: scores)
            let ranked = VoiceAgentLoop.rankControlsForQwen(
                snapshot: bigSnap, shortlist: shortlist, choice: choice, semantic: nil, query: "make a PDF", limit: 10
            )
            precondition(ranked.controls.count == 10, "Expected 10 ranked controls, got \(ranked.controls.count)")
            precondition(ranked.controls.contains(where: { $0.id == "c14" && $0.label == "Export as PDF" }),
                         "Ranked shortlist must preserve Jeff's top candidate c14")
            precondition(ranked.controls.contains(where: { $0.id == "c19" && $0.role == "AXSearchField" }),
                         "Ranked shortlist must always preserve editable input fields")

            // (8g) Structural nonexistent control_id guard (always blocks) + log-only shadow default for
            //      target/label synonyms ("Sign In" -> "Log In") + LAN Qwen thinking-off payload!
            let guardLoop = VoiceAgentLoop()
            var guardDispatches = 0
            let guardRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Finder", appProfile: "native", frontWindow: guardDispatches > 0 ? "Signed In" : "Home",
                        tabs: [], controls: [.init(id: "c1", label: "Log In", role: "AXButton", container: "window", x: 50, y: 100)],
                        runningApps: ["Finder"], installedApps: [], frontPID: 108, frontWindowID: 1080, sceneRevision: guardDispatches + 1
                    )
                },
                readScreen: { _ in [] },
                execute: { _, _, _ in guardDispatches += 1; return "Clicked" },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            // Nonexistent control_id ("c99") MUST ALWAYS be blocked deterministically before dispatch!
            guardLoop.transport = { _, _ in
                Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Recents\",\"control_id\":\"c99\",\"done\":true}"}}]}"#.utf8)
            }
            let nonexistentOut = try await guardLoop.run("Open Recents", server: .m5, runtime: guardRT, useLocalGemma: false)
            precondition(guardDispatches == 0 && guardLoop.tasks.last?.status == "awaiting_clarification",
                         "Nonexistent control_id must always block before dispatch; got disp=\(guardDispatches) out=\(nonexistentOut)")

            // Bound target identity guard: mismatched target ("Save as PDF" -> c1 "Log In") MUST block,
            // while binding `target` to the resolved control label ("Log In" -> c1 "Log In") succeeds!
            guardLoop.transport = { _, _ in
                Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Save as PDF\",\"control_id\":\"c1\",\"done\":true}"}}]}"#.utf8)
            }
            _ = try await guardLoop.run("Save as PDF", server: .m5, runtime: guardRT, useLocalGemma: false)
            precondition(guardDispatches == 0, "Bound target identity guard must block mismatched target/control_id; disp=\(guardDispatches)")

            guardLoop.transport = { _, _ in
                Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Log In\",\"control_id\":\"c1\",\"done\":true}"}}]}"#.utf8)
            }
            _ = try await guardLoop.run("Sign in", server: .m5, runtime: guardRT, useLocalGemma: false)
            precondition(guardDispatches == 1, "Exact bound target Log In -> c1 Log In must succeed on semantic request 'Sign in'; disp=\(guardDispatches)")

            // LAN Forge custom payload disables hidden <think> while cloud OpenAI stays clean.
            let lanQwenCfg = QwenAdvisor.CustomConfig(baseURL: "http://127.0.0.1:8099/v1", model: "qwen4-35b-a3b")
            precondition(lanQwenCfg.supportsDisableThinkingKwargs)
            CustomAPIStore.update(lanQwenCfg, persist: false)
            let lanPayload = String(data: try VoiceAgentLoop.buildChatPayload(messages: [["role": "user", "content": "hi"]], server: .custom), encoding: .utf8)!
            precondition(lanPayload.contains("enable_thinking"), "LAN Qwen custom payload must disable thinking")
            CustomAPIStore.resetForTests()

            // (8h) Pass-2 live-session regressions + 5 architectural requirements:
            //   1. Dialog-dismissal phrases ("cancel this dialog", "you have File dialog open, cancel it")
            //      must NOT be swallowed by imperative negation, while bare "cancel" & "don't click Save" stay true.
            precondition(!VoiceControl.isImperativeNegation("so, cancel this dialog, you already have a session open"))
            precondition(!VoiceControl.isImperativeNegation("Well, because you have File dialog open, cancel it."))
            precondition(!VoiceControl.isImperativeNegation("Click Cancel on the sheet"))
            precondition(VoiceControl.isImperativeNegation("cancel"))
            precondition(VoiceControl.isImperativeNegation("don't click Save"))
            precondition(VoiceControl.isImperativeNegation("I said stop"))

            //   2. Model-generated structured JSON plans validate strictly into ExpectedEffect subgoals
            //      (zero hardcoded English sentence splitting or verb heuristics!).
            let parsedPlan = VoiceAgentLoop.parseValidatedPlan(
                raw: #"{"tool":"press_key","keys":["cmd","p"],"done":false,"plan":[{"goal":"Open Print dialog","expect":"dialog_opened"},{"goal":"Save page as PDF to Downloads","expect":"file_created","target":"Downloads:.pdf"}]}"#,
                utterance: "Save this page as PDF to Downloads"
            )
            precondition(parsedPlan?.count == 2 && parsedPlan?[0].expect == .dialogOpened && parsedPlan?[1].expect == .fileCreated && parsedPlan?[1].target == "Downloads:.pdf",
                         "Structured plan must validate ExpectedEffect + target; got \(String(describing: parsedPlan))")
            let singlePlan = VoiceAgentLoop.parseValidatedPlan(raw: #"{"tool":"press_key","keys":["cmd","p"],"plan":[{"goal":"Save page as PDF","expect":"file_created","target":"Downloads:.pdf"}]}"#)
            precondition(singlePlan?.count == 1 && singlePlan?[0].expect == .fileCreated, "Single-goal structured plan must be accepted")

            //   3. Save-to-PDF Step-2 narration-in-reply regression + Real FileManager disk verification!
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("cc-pdf-verify-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let pdfLoop = VoiceAgentLoop()
            var pdfStage = 0
            var pdfModelTurn = 0
            var clickedPDFButton = false
            pdfLoop.transport = { _, _ in
                pdfModelTurn += 1
                switch pdfModelTurn {
                case 1:
                    // Step 1: open Print dialog with structured plan
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"press_key\",\"keys\":[\"cmd\",\"p\"],\"done\":false,\"plan\":[{\"goal\":\"Open Print dialog\",\"expect\":\"dialog_opened\"},{\"goal\":\"Save as PDF to Downloads\",\"expect\":\"file_created\",\"target\":\"Downloads:.pdf\"}]}"}}]}"#.utf8)
                case 2:
                    // Step 2: Regression! Planner narrates inside reply AFTER Step 1 executed!
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"Now I would need to select PDF from the print dialog to save it.\"}"}}]}"#.utf8)
                default:
                    // Step 3 (after narration retry bounces it back): actually clicks PDF Save!
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Save as PDF\",\"control_id\":\"c2\",\"done\":true}"}}]}"#.utf8)
                }
            }
            let pdfRT = AgentToolRuntime(
                observe: { _ in
                    if pdfStage == 0 {
                        return AgentWorldSnapshot(
                            frontApp: "Safari", appProfile: "browser", frontWindow: "Article",
                            tabs: [.init(index: 1, title: "Article", active: true)],
                            controls: [.init(id: "c1", label: "Share", role: "AXButton", x: 100, y: 40)],
                            runningApps: ["Safari"], installedApps: [], frontPID: 201, frontWindowID: 2010, sceneRevision: 1
                        )
                    } else if pdfStage == 1 {
                        return AgentWorldSnapshot(
                            frontApp: "Safari", appProfile: "browser", frontWindow: "Print",
                            environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true),
                            tabs: [],
                            controls: [
                                .init(id: "c2", label: "Save as PDF", role: "AXButton", container: "sheet", x: 200, y: 300),
                                .init(id: "c3", label: "Cancel", role: "AXButton", container: "sheet", x: 120, y: 300),
                            ],
                            runningApps: ["Safari"], installedApps: [], frontPID: 201, frontWindowID: 2010, sceneRevision: 2
                        )
                    }
                    return AgentWorldSnapshot(
                        frontApp: "Safari", appProfile: "browser", frontWindow: "Article",
                        tabs: [.init(index: 1, title: "Article", active: true)],
                        controls: [.init(id: "c1", label: "Share", role: "AXButton", x: 100, y: 40)],
                        runningApps: ["Safari"], installedApps: [], frontPID: 201, frontWindowID: 2010, sceneRevision: 3
                    )
                },
                readScreen: { _ in [] },
                execute: { call, _, _ in
                    if case .pressKey = call { pdfStage = 1; return "Pressed cmd+p" }
                    if case .click = call {
                        clickedPDFButton = true
                        pdfStage = 2
                        // Write a real PDF file into tmpDir to exercise real FileManager verification!
                        let pdfURL = tmpDir.appendingPathComponent("Article.pdf")
                        try Data("%PDF-1.4\n%%EOF\n".utf8).write(to: pdfURL)
                        return "Clicked Save as PDF"
                    }
                    return "OK"
                },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                verifySavedFile: { expected, _, since in
                    VoiceAgentLoop.defaultVerifySavedFile(expectedName: expected, folderHint: nil, since: since, searchDirectories: [tmpDir])
                },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await pdfLoop.run("Save this page as PDF to Downloads", server: .m5, runtime: pdfRT, useLocalGemma: false)
            precondition(clickedPDFButton && pdfModelTurn == 3,
                         "Step-2 narration retry must bounce planner back to click Save as PDF; turns=\(pdfModelTurn) clicked=\(clickedPDFButton)")
            let pdfTask = pdfLoop.tasks.last
            precondition(pdfTask?.status == "completed" && pdfTask?.artifacts.first?.verifiedOnDisk == true && pdfTask?.artifacts.first?.name == "Article.pdf",
                         "Real FileManager check must verify Article.pdf on disk; artifacts=\(String(describing: pdfTask?.artifacts)) status=\(String(describing: pdfTask?.status))")

            //   4. Missing-file disk verification: when Save closes without creating any file in tmpDir,
            //      `.fileCreated` subgoal MUST NOT be falsely marked verified!
            let missingTmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("cc-pdf-miss-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: missingTmpDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: missingTmpDir) }
            let missLoop = VoiceAgentLoop()
            var missStage = 0
            var missTurns = 0
            missLoop.transport = { _, _ in
                missTurns += 1
                if missTurns == 1 {
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Save\",\"control_id\":\"c1\",\"done\":true,\"plan\":[{\"goal\":\"Save report.pdf to Downloads\",\"expect\":\"file_created\",\"target\":\"Downloads:report.pdf\"},{\"goal\":\"Confirm saved\",\"expect\":\"any_change\"}]}"}}]}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"The save dialog closed, but report.pdf was not found in Downloads.\"}"}}]}"#.utf8)
            }
            let missRT = AgentToolRuntime(
                observe: { _ in
                    if missStage == 0 {
                        return AgentWorldSnapshot(
                            frontApp: "Preview", appProfile: "native", frontWindow: "Save",
                            environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true),
                            tabs: [], controls: [.init(id: "c1", label: "Save", role: "AXDefaultButton", container: "sheet", x: 200, y: 200)],
                            runningApps: ["Preview"], installedApps: [], frontPID: 202, frontWindowID: 2020, sceneRevision: 1
                        )
                    }
                    return AgentWorldSnapshot(
                        frontApp: "Preview", appProfile: "native", frontWindow: "Doc",
                        tabs: [], controls: [.init(id: "c2", label: "Share", role: "AXButton", x: 100, y: 40)],
                        runningApps: ["Preview"], installedApps: [], frontPID: 202, frontWindowID: 2020, sceneRevision: 2
                    )
                },
                readScreen: { _ in [] },
                execute: { _, _, _ in missStage = 1; return "Clicked Save" },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                verifySavedFile: { expected, _, since in
                    VoiceAgentLoop.defaultVerifySavedFile(expectedName: expected, folderHint: nil, since: since, searchDirectories: [missingTmpDir])
                },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await missLoop.run("Save report.pdf to Downloads", server: .m5, runtime: missRT, useLocalGemma: false)
            precondition(missTurns == 2, "Missing file on disk must refuse premature done and re-enter planner; turns=\(missTurns)")
            precondition(missLoop.tasks.last?.checklist.first?.status != "verified",
                         "Missing file must NEVER mark .fileCreated checklist item as verified")

            //   5. Multi-step `open_url` continuation (`!shouldVerify` branch must honor pending checklist items!)
            let urlLoop = VoiceAgentLoop()
            var urlStep = 0
            var didTypeSearch = false
            urlLoop.transport = { _, _ in
                urlStep += 1
                if urlStep == 1 {
                    // Planner emits structured plan AND prematurely sets done:true on bare open_url!
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"open_url\",\"url\":\"https://x.com\",\"done\":true,\"plan\":[{\"goal\":\"Open X\",\"expect\":\"window_or_tab_changed\"},{\"goal\":\"Search anemll\",\"expect\":\"control_changed\"}]}"}}]}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"type_text\",\"text\":\"anemll\",\"submit\":true,\"done\":true}"}}]}"#.utf8)
            }
            let urlRT = AgentToolRuntime(
                observe: { _ in
                    let title = didTypeSearch ? "anemll - Search / X" : (urlStep == 0 ? "Apple" : "X")
                    return AgentWorldSnapshot(
                        frontApp: "Safari", appProfile: "browser", frontWindow: title,
                        tabs: [.init(index: 1, title: title, active: true)],
                        controls: [.init(id: "c1", label: "Search", role: "AXSearchField", container: "web page", x: 500, y: 80)],
                        runningApps: ["Safari"], installedApps: [], frontPID: 203, frontWindowID: 2030, sceneRevision: urlStep + (didTypeSearch ? 10 : 1)
                    )
                },
                readScreen: { _ in [] },
                execute: { call, _, _ in
                    if case .typeText(let txt, _, _) = call, txt == "anemll" { didTypeSearch = true }
                    return "OK"
                },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await urlLoop.run("Open X and search for anemll", server: .m5, runtime: urlRT, useLocalGemma: false)
            precondition(didTypeSearch && urlStep == 2,
                         "Multi-step open_url with pending checklist must continue to Step 2 search; steps=\(urlStep) typed=\(didTypeSearch)")

            //   6. Standard dialog button ("Cancel") must NOT be falsely vetoed by Jeff on standalone dialog!
            let dlgLoop = VoiceAgentLoop()
            var clickedCancel = false
            dlgLoop.parallelJeffChooser = { _, _, _, opts in
                var probs = Array(repeating: 0.01, count: opts.count + 1)
                probs[opts.count] = 0.97 // Jeff predicts none=97%
                return JeffChooser.Choice(index: nil, confidence: 0.97, modelMilliseconds: 20, scores: try JeffChooser.Scores(probs, count: opts.count))
            }
            dlgLoop.transport = { _, _ in
                Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Cancel\",\"control_id\":\"c1\",\"done\":true}"}}]}"#.utf8)
            }
            let dlgRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Screen Sharing", appProfile: "native", frontWindow: clickedCancel ? "All Connections" : "Connect to:",
                        tabs: [],
                        controls: clickedCancel ? [] : [
                            .init(id: "c1", label: "Cancel", role: "AXButton", x: 120, y: 200),
                            .init(id: "c2", label: "Connect", role: "AXDefaultButton", x: 220, y: 200),
                        ],
                        runningApps: ["Screen Sharing"], installedApps: [], frontPID: 204, frontWindowID: 2040, sceneRevision: clickedCancel ? 2 : 1
                    )
                },
                readScreen: { _ in [] },
                execute: { call, _, _ in
                    if case .click(let t, _, _, _) = call, t == "Cancel" { clickedCancel = true }
                    return "Clicked Cancel"
                },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let dlgOut = try await dlgLoop.run("This dialog should be closed", server: .m5, runtime: dlgRT, useLocalGemma: false)
            precondition(clickedCancel && dlgOut == .replied("Clicked Cancel"),
                         "Standard dialog Cancel button must not be falsely vetoed by Jeff; out=\(dlgOut)")

            // (8i) Handoff P0/P1 regressions (docs/CC-session-modal-handoff.md):
            //   1. Bulk destructive "Close All" MUST pause for Yes/No confirmation (menu & button)!
            let emptySnap = AgentWorldSnapshot(frontApp: "Screen Sharing", appProfile: "native", frontWindow: "All Connections", tabs: [], controls: [], runningApps: [], installedApps: [])
            precondition(VoiceControl.isSensitiveAction("Close All"), "Close All must be sensitive")
            precondition(AgentToolCall.pressMenu(path: ["Window", "Close All"]).requiresConfirmation(snapshot: emptySnap),
                         "Window -> Close All menu must require confirmation")
            precondition(AgentToolCall.click(target: "Close All", doubleClick: false, anchorID: nil, controlID: nil).requiresConfirmation(snapshot: emptySnap),
                         "Click Close All must require confirmation")

            //   2. Prohibition vs Question guard consistency ("Do not click Library", "do not click Delete")!
            precondition(!VoiceCommand.isQuestion("Do not click Library"), "Prohibition must not be classified as question")
            precondition(!VoiceCommand.isQuestion("do not click Delete"), "Prohibition must not be classified as question")
            precondition(VoiceControl.isImperativeNegation("Do not click Library"), "Do not click Library must trigger negation")
            precondition(VoiceControl.isImperativeNegation("do not click Delete"), "do not click Delete must trigger negation")

            //   3. Modal input scope enforcement: when hasSheetOrDialog == true, parent toolbar click,
            //      parent File menu, and parent Cmd+O shortcut MUST NEVER reach the executor!
            let modalLoop = VoiceAgentLoop()
            var modalDispatches = 0
            var modalTurn = 0
            modalLoop.transport = { _, _ in
                modalTurn += 1
                switch modalTurn {
                case 1: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Share\",\"control_id\":\"c1\",\"done\":false}"}}]}"#.utf8)
                case 2: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"press_menu\",\"path\":[\"File\",\"Open…\"],\"done\":false}"}}]}"#.utf8)
                case 3: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"press_key\",\"keys\":[\"cmd\",\"o\"],\"done\":false}"}}]}"#.utf8)
                default: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Cancel\",\"control_id\":\"c2\",\"done\":true}"}}]}"#.utf8)
                }
            }
            var modalOpen = true
            let modalRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Safari", appProfile: "browser", frontWindow: modalOpen ? "Print" : "Article",
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: modalOpen),
                        tabs: [],
                        controls: modalOpen ? [
                            .init(id: "c1", label: "Share", role: "AXButton", container: "toolbar", x: 50, y: 40),
                            .init(id: "c2", label: "Cancel", role: "AXButton", container: "sheet", x: 200, y: 300),
                            .init(id: "c3", label: "Print", role: "AXDefaultButton", container: "sheet", x: 280, y: 300),
                        ] : [.init(id: "c1", label: "Share", role: "AXButton", container: "toolbar", x: 50, y: 40)],
                        runningApps: ["Safari"], installedApps: [], frontPID: 205, frontWindowID: 2050, sceneRevision: modalOpen ? 1 : 2
                    )
                },
                readScreen: { _ in [] },
                execute: { call, _, _ in
                    modalDispatches += 1
                    if case .click(let t, _, _, _) = call, t == "Cancel" {
                        modalOpen = false
                        return "Clicked Cancel"
                    }
                    preconditionFailure("Blocked parent action leaked through open modal: \(call)")
                },
                confirm: { _, _ in preconditionFailure("Unexpected confirm") },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await modalLoop.run("Cancel the print dialog", server: .m5, runtime: modalRT, useLocalGemma: false)
            precondition(modalDispatches == 1 && !modalOpen,
                         "Modal scope guard must block parent toolbar/menu/Cmd+O and allow only modal Cancel; disp=\(modalDispatches)")

            //   4. Typed plan validation & strict artifact identity (no 0-byte decoy, no substring match,
            //      no auto-tick on untyped any_change, no path leak, and Cancel never satisfies fileCreated!)
            let untypedCheck = VoiceAgentLoop.verifyGoalItemOutcome(
                item: .init(id: "g1", description: "Generic step", expect: .anyChange, target: nil, status: "pending", evidence: nil),
                call: .click(target: "Next", doubleClick: false, anchorID: nil, controlID: "c1"),
                before: emptySnap, after: emptySnap, executorVerified: true, verifiedDiskFile: nil, hasActiveDiskVerifier: false
            )
            precondition(!untypedCheck.satisfied, "Untyped any_change must NEVER auto-tick by step order")

            //   5. Reject 0-byte decoy and substring-match lookalike (Q4_Budget_old.pdf != Q4_Budget.pdf),
            //      and ensure Cancel closing a sheet NEVER satisfies .fileCreated!
            let strictTmp = FileManager.default.temporaryDirectory.appendingPathComponent("cc-strict-fs-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: strictTmp, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: strictTmp) }
            try Data().write(to: strictTmp.appendingPathComponent("Q4_Budget.pdf")) // 0-byte decoy!
            try Data("%PDF-1.4\n%%EOF\n".utf8).write(to: strictTmp.appendingPathComponent("Q4_Budget_old.pdf")) // wrong name!
            let rejectedDecoy = VoiceAgentLoop.defaultVerifySavedFile(expectedName: "Q4_Budget.pdf", folderHint: nil, since: Date().addingTimeInterval(-5), searchDirectories: [strictTmp])
            precondition(rejectedDecoy == nil, "Must reject 0-byte file and Q4_Budget_old.pdf substring decoy; got \(String(describing: rejectedDecoy))")
            try Data("%PDF-1.4\nreal\n%%EOF\n".utf8).write(to: strictTmp.appendingPathComponent("Q4_Budget.pdf"))
            let acceptedReal = VoiceAgentLoop.defaultVerifySavedFile(expectedName: "Q4_Budget.pdf", folderHint: nil, since: Date().addingTimeInterval(-5), searchDirectories: [strictTmp])
            precondition(acceptedReal?.fileName == "Q4_Budget.pdf" && (acceptedReal?.byteSize ?? 0) > 0, "Real nonempty Q4_Budget.pdf must verify")

            let sheetSnap = AgentWorldSnapshot(frontApp: "Preview", appProfile: "native", frontWindow: "Save",
                                               environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true),
                                               tabs: [], controls: [.init(id: "c1", label: "Cancel", role: "AXButton", container: "sheet", x: 100, y: 100)],
                                               runningApps: [], installedApps: [])
            let closedSnap = AgentWorldSnapshot(frontApp: "Preview", appProfile: "native", frontWindow: "Doc",
                                                environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
                                                tabs: [], controls: [], runningApps: [], installedApps: [])
            let cancelCheck = VoiceAgentLoop.verifyGoalItemOutcome(
                item: .init(id: "g1", description: "Save PDF", expect: .fileCreated, target: ".pdf", status: "pending", evidence: nil),
                call: .click(target: "Cancel", doubleClick: false, anchorID: nil, controlID: "c1"),
                before: sheetSnap, after: closedSnap, executorVerified: false, verifiedDiskFile: nil, hasActiveDiskVerifier: false
            )
            precondition(!cancelCheck.satisfied, "Cancel closing a Save sheet must NEVER satisfy .fileCreated")

            //   6. Privacy check: TaskArtifact.artifactSummary must NEVER leak absolute local paths,
            //      and missing-file reply MUST NOT mark task status == "completed"!
            precondition(missLoop.tasks.last?.status != "completed",
                         "Unified completion gate: missing file on disk must NEVER mark task completed; status=\(String(describing: missLoop.tasks.last?.status))")
            let summaryStr = pdfLoop.tasks.last?.artifactSummary ?? ""
            precondition(!summaryStr.contains("/var/") && !summaryStr.contains("/Users/") && !summaryStr.contains("/private/"),
                         "artifactSummary must not leak absolute filesystem paths into planner prompts: \(summaryStr)")

            // 8j. Pass-3 Desktop Scope, Strict Visual Target Evidence, Full Utterance Retry & Circuit Breaker:
            //   1. Tool parsing for desktop scope (`read_screen(scope:"desktop")`, `read_desktop`,
            //      `look_at_screen(region:"right", scope:"desktop")`).
            precondition(AgentToolCall.parse(raw: #"{"tool":"read_screen","scope":"desktop"}"#) == .readDesktop,
                         "read_screen with scope:desktop must parse to .readDesktop")
            precondition(AgentToolCall.parse(raw: #"{"tool":"read_screen","scope":"display"}"#) == .readDesktop,
                         "read_screen with scope:display must parse to .readDesktop")
            precondition(AgentToolCall.parse(raw: #"{"tool":"read_desktop"}"#) == .readDesktop,
                         "read_desktop alias must parse to .readDesktop")
            precondition(AgentToolCall.parse(raw: #"{"tool":"look_at_screen","query":"PSE bill","region":"right","scope":"desktop"}"#)
                         == .lookAtScreen(query: "PSE bill", region: "right", mode: "locate", scope: "desktop"),
                         "look_at_screen must preserve region:right and scope:desktop")

            //   2. Strict visual target evidence: returning an unrelated label ("Organized" for "PSE bill",
            //      or "Print" for "PDF dropdown menu") MUST NOT mint a clickable anchor_id and MUST mark
            //      the step contradicted, whereas a matching desktop label DOES mint a "desktop visual" anchor!
            let visLoop = VoiceAgentLoop()
            var visTurn = 0
            var seenDesktopVisionCapture = false
            var seenUnrelatedRejection = false
            var seenDesktopAnchorPos = false
            visLoop.transport = { body, _ in
                visTurn += 1
                let bodyStr = String(data: body, encoding: .utf8) ?? ""
                if bodyStr.contains("saw unrelated label") && bodyStr.contains("Organized") {
                    seenUnrelatedRejection = true
                }
                if bodyStr.contains("desktop visual right") {
                    seenDesktopAnchorPos = true
                }
                switch visTurn {
                case 1:
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"look_at_screen\",\"query\":\"PSE bill\",\"region\":\"right\",\"scope\":\"window\",\"done\":false}"}}]}"#.utf8)
                case 2:
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"look_at_screen\",\"query\":\"PSE bill\",\"region\":\"right\",\"scope\":\"desktop\",\"done\":false}"}}]}"#.utf8)
                default:
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"message\":\"Found PSE electric bill on desktop.\"}"}}]}"#.utf8)
                }
            }
            var visionCallIndex = 0
            visLoop.localVision = { _, _, _ in
                visionCallIndex += 1
                if visionCallIndex == 1 {
                    // Hallucinated unrelated Finder folder instead of PSE bill!
                    return AgentVisualFinding(found: true, label: "Organized", xPct: 55, yPct: 45, reason: "Folder Organized")
                }
                return AgentVisualFinding(found: true, label: "PSE electric bill.pdf", xPct: 88, yPct: 42, reason: "PDF icon on right side of desktop")
            }
            let visRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Finder", appProfile: "native", frontWindow: "Misc",
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false, desktopExposedPct: 38),
                        tabs: [], controls: [], runningApps: ["Finder"], installedApps: [],
                        frontPID: 401, frontWindowID: 4010, sceneRevision: 1
                    )
                },
                readScreen: { _ in [] },
                captureScreen: { _ in
                    AgentVisualFrame(jpegData: Data([0xFF, 0xD8]), width: 1000, height: 800, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800), windowID: 4010, pid: 401, appName: "Finder", redactedCount: 0)
                },
                captureDesktopScreen: { _ in
                    seenDesktopVisionCapture = true
                    return AgentVisualFrame(jpegData: Data([0xFF, 0xD8]), width: 1560, height: 1440, bounds: CGRect(x: 1000, y: 0, width: 1560, height: 1440), windowID: 0, pid: 0, appName: "Desktop", redactedCount: 0)
                },
                execute: { _, _, _ in "ok" },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let visOutcome = try await visLoop.run("Find PSE bill on the right side of desktop", server: .m5, runtime: visRT, useLocalGemma: false)
            precondition(seenUnrelatedRejection, "Unrelated VLM label 'Organized' for 'PSE bill' must be rejected without minting an anchor")
            precondition(seenDesktopVisionCapture, "look_at_screen(scope:'desktop') must invoke runtime.captureDesktopScreen")
            precondition(seenDesktopAnchorPos, "Matched desktop visual anchor must carry 'desktop visual' pos tag in next-step OCR snapshot")
            if case .replied(let msg) = visOutcome {
                precondition(msg.contains("PSE"), "Expected final reply referencing PSE; got \(msg)")
            } else { preconditionFailure("Expected replied from visLoop") }

            //   3. `readDesktop` invokes `runtime.readDesktopScreen` and exposes desktop OCR anchors.
            let deskLoop = VoiceAgentLoop()
            var deskTurn = 0
            var desktopOCRInvoked = false
            var sawDesktopAnchorInPrompt = false
            deskLoop.transport = { body, _ in
                deskTurn += 1
                let bodyStr = String(data: body, encoding: .utf8) ?? ""
                if bodyStr.contains("PSE electric bill.pdf") && bodyStr.contains("desktop") {
                    sawDesktopAnchorInPrompt = true
                }
                if deskTurn == 1 {
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"read_screen\",\"scope\":\"desktop\",\"done\":false}"}}]}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"message\":\"PSE bill is on the desktop.\"}"}}]}"#.utf8)
            }
            let deskRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Finder", appProfile: "native", frontWindow: "Misc",
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false, desktopExposedPct: 40),
                        tabs: [], controls: [], runningApps: ["Finder"], installedApps: [],
                        frontPID: 402, frontWindowID: 4020, sceneRevision: 1
                    )
                },
                readScreen: { _ in [] },
                readDesktopScreen: { _ in
                    desktopOCRInvoked = true
                    return [.init(id: 501, text: "PSE electric bill.pdf", pos: "desktop right", scope: "desktop", x: 2404, y: 520)]
                },
                execute: { _, _, _ in "ok" },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await deskLoop.run("Check desktop for PSE bill", server: .m5, runtime: deskRT, useLocalGemma: false)
            precondition(desktopOCRInvoked && sawDesktopAnchorInPrompt,
                         "read_screen(scope:'desktop') must read exposed desktop OCR and pass anchors to planner")

            //   4. Untruncated 150-char utterance preserved on explicit retry (`retryTaskID`).
            let retryLoop = VoiceAgentLoop()
            let longCmd = "Find the Puget Sound Energy electric bill PDF on the right side of the desktop and move that exact document into the Misc folder on the left side"
            precondition(longCmd.count > 120, "Test utterance must exceed old 120-char truncation cap")
            var retryTurn = 0
            var sawUntruncatedTailOnRetry = false
            retryLoop.transport = { body, _ in
                retryTurn += 1
                let bodyStr = String(data: body, encoding: .utf8) ?? ""
                if retryTurn == 2 && bodyStr.contains("into the Misc folder on the left side") {
                    sawUntruncatedTailOnRetry = true
                }
                if retryTurn == 1 {
                    return Data(#"{"choices":[{"message":{"content":"not-json"}}]}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"message\":\"Retried with full instruction.\"}"}}]}"#.utf8)
            }
            let retryRT = AgentToolRuntime(
                observe: { _ in emptySnap },
                readScreen: { _ in [] },
                execute: { _, _, _ in "ok" },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await retryLoop.run(longCmd, server: .m5, runtime: retryRT, useLocalGemma: false)
            let failedID = retryLoop.tasks.last?.id
            precondition(failedID != nil, "Expected failed task to retry")
            _ = try await retryLoop.run(longCmd, server: .m5, runtime: retryRT, retryTaskID: failedID, useLocalGemma: false)
            precondition(sawUntruncatedTailOnRetry, "Explicit retry must preserve full untruncated utterance beyond 120 chars")

            //   5. Planner failure circuit breaker: 2 consecutive transport failures enter cooldown so turn 3
            //      immediately returns `.unavailable` with 0 additional transport calls; `reset()` clears it!
            let cbLoop = VoiceAgentLoop()
            var cbTransportCalls = 0
            cbLoop.transport = { _, _ in
                cbTransportCalls += 1
                throw URLError(.timedOut)
            }
            let cbRT = AgentToolRuntime(
                observe: { _ in emptySnap },
                readScreen: { _ in [] },
                execute: { _, _, _ in "ok" },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let cb1 = try await cbLoop.run("Turn 1", server: .m5, runtime: cbRT, useLocalGemma: false)
            let cb2 = try await cbLoop.run("Turn 2", server: .m5, runtime: cbRT, useLocalGemma: false)
            let cb3 = try await cbLoop.run("Turn 3", server: .m5, runtime: cbRT, useLocalGemma: false)
            guard case .unavailable = cb1, case .unavailable = cb2, case .unavailable = cb3 else {
                preconditionFailure("Expected .unavailable on all 3 circuit-breaker turns")
            }
            precondition(cbTransportCalls == 2, "Circuit breaker must short-circuit turn 3 without calling transport; calls=\(cbTransportCalls)")
            cbLoop.reset()
            _ = try await cbLoop.run("Turn 4 after reset", server: .m5, runtime: cbRT, useLocalGemma: false)
            precondition(cbTransportCalls == 3, "reset() must clear planner cooldown; calls=\(cbTransportCalls)")

            // 8k. WF4 Active Menu Surface, Split Button, Bound Target Identity, Visual Relevance,
            //     Empty Scope Switch, A->B->A Cycle Guard & Delayed Transition Recheck:
            //   1. Active menu owns input: underlying sheet Print/Cancel/opener, non-menu anchors,
            //      clickAt, pressMenu, and Cmd+P are ALL blocked; ONLY open menu child & Escape pass!
            let openMenuSnap = AgentWorldSnapshot(
                frontApp: "Xcode", appProfile: "native", frontWindow: "Print",
                environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true, hasOpenMenu: true, activeSurface: "menu", menuItemCount: 2),
                tabs: [],
                controls: [
                    .init(id: "c1", label: "Save as PDF…", role: "AXMenuItem", container: "menu", x: 180, y: 540),
                    .init(id: "c2", label: "Open in Preview", role: "AXMenuItem", container: "menu", x: 180, y: 565),
                    .init(id: "c3", label: "PDF", role: "AXMenuButton", container: "sheet", actions: ["press", "show_menu"], x: 150, y: 500),
                    .init(id: "c4", label: "Print", role: "AXButton", container: "sheet", enabled: false, x: 520, y: 500, isDefault: true),
                    .init(id: "c5", label: "Cancel", role: "AXButton", container: "sheet", x: 440, y: 500, isCancel: true)
                ],
                runningApps: ["Xcode"], installedApps: [],
                screenText: [
                    .init(id: 1, text: "Print", pos: "bottom right", scope: "window", x: 520, y: 500),
                    .init(id: 2, text: "Save as PDF…", pos: "menu", scope: "menu", x: 180, y: 540)
                ],
                frontPID: 501, frontWindowID: 5010, sceneRevision: 1
            )
            precondition(VoiceAgentLoop.modalScopeViolation(call: .click(target: "Print", doubleClick: false, anchorID: nil, controlID: "c4"), snapshot: openMenuSnap) != nil,
                         "Disabled Print behind open menu must be blocked")
            precondition(VoiceAgentLoop.modalScopeViolation(call: .click(target: "Cancel", doubleClick: false, anchorID: nil, controlID: "c5"), snapshot: openMenuSnap) != nil,
                         "Underlying sheet Cancel must be blocked while menu owns input")
            precondition(VoiceAgentLoop.modalScopeViolation(call: .click(target: "PDF", doubleClick: false, anchorID: nil, controlID: "c3"), snapshot: openMenuSnap) != nil,
                         "Menu opener PDF must be blocked while menu is already open")
            precondition(VoiceAgentLoop.modalScopeViolation(call: .click(target: "Print", doubleClick: false, anchorID: 1, controlID: nil), snapshot: openMenuSnap) != nil,
                         "Window-scoped OCR anchor for disabled Print must be blocked")
            precondition(VoiceAgentLoop.modalScopeViolation(call: .clickAt(xPct: 85, yPct: 88, doubleClick: false), snapshot: openMenuSnap) != nil,
                         "Coordinate click_at must be blocked while menu owns input")
            precondition(VoiceAgentLoop.modalScopeViolation(call: .pressMenu(path: ["File", "Print…"]), snapshot: openMenuSnap) != nil,
                         "Menu bar press_menu must be blocked while popup menu owns input")
            precondition(VoiceAgentLoop.modalScopeViolation(call: .pressKey(keys: ["cmd", "p"]), snapshot: openMenuSnap) != nil,
                         "Cmd+P must be blocked while popup menu owns input")
            precondition(VoiceAgentLoop.modalScopeViolation(call: .click(target: "Save as PDF…", doubleClick: false, anchorID: nil, controlID: "c1"), snapshot: openMenuSnap) == nil,
                         "Open menu item Save as PDF… must be allowed")
            precondition(VoiceAgentLoop.modalScopeViolation(call: .click(target: "Save as PDF…", doubleClick: false, anchorID: 2, controlID: nil), snapshot: openMenuSnap) == nil,
                         "Menu-scoped OCR anchor Save as PDF… must be allowed")
            precondition(VoiceAgentLoop.modalScopeViolation(call: .pressKey(keys: ["escape"]), snapshot: openMenuSnap) == nil,
                         "Escape must be allowed to dismiss an open menu")

            //   2. Non-English & non-PDF split button works generically with zero English phrases!
            let frenchMenuSnap = AgentWorldSnapshot(
                frontApp: "DaVinci Resolve", appProfile: "native", frontWindow: "Exporter",
                environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true, hasOpenMenu: true, activeSurface: "menu", menuItemCount: 1),
                tabs: [],
                controls: [
                    .init(id: "c1", label: "Exporter en MP4…", role: "AXMenuItem", container: "menu", x: 200, y: 400),
                    .init(id: "c2", label: "Annuler", role: "AXButton", container: "sheet", x: 300, y: 360, isCancel: true)
                ],
                runningApps: ["DaVinci Resolve"], installedApps: []
            )
            precondition(VoiceAgentLoop.modalScopeViolation(call: .click(target: "Annuler", doubleClick: false, anchorID: nil, controlID: "c2"), snapshot: frenchMenuSnap) != nil,
                         "Underlying French sheet button must be blocked while open menu owns input")
            precondition(VoiceAgentLoop.modalScopeViolation(call: .click(target: "Exporter en MP4…", doubleClick: false, anchorID: nil, controlID: "c1"), snapshot: frenchMenuSnap) == nil,
                         "French open menu item must be allowed generically")

            //   3. Bound target identity: `Save as PDF` paired with Print's control_id OR Print's anchor_id
            //      OR conflicting dual IDs MUST result in ZERO writes!
            let idLoop = VoiceAgentLoop()
            var idDispatches = 0
            var idTurn = 0
            idLoop.transport = { _, _ in
                idTurn += 1
                switch idTurn {
                case 1: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"read_screen\",\"done\":false}"}}]}"#.utf8)
                case 2: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Save as PDF\",\"anchor_id\":1,\"done\":false}"}}]}"#.utf8)
                case 3: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Save as PDF\",\"control_id\":\"c4\",\"done\":false}"}}]}"#.utf8)
                case 4: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Save as PDF\",\"control_id\":\"c1\",\"anchor_id\":1,\"done\":false}"}}]}"#.utf8)
                default: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Save as PDF…\",\"control_id\":\"c1\",\"done\":true}"}}]}"#.utf8)
                }
            }
            var sheetControls = [
                AgentWorldSnapshot.ControlItem(id: "c1", label: "Save as PDF…", role: "AXMenuItem", container: "menu", x: 180, y: 540),
                AgentWorldSnapshot.ControlItem(id: "c4", label: "Print", role: "AXButton", container: "menu", x: 520, y: 500)
            ]
            var clickedSavePDF = false
            let idRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Xcode", appProfile: "native", frontWindow: clickedSavePDF ? "Save" : "Print",
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true, hasOpenMenu: !clickedSavePDF, activeSurface: clickedSavePDF ? "sheet" : "menu", menuItemCount: clickedSavePDF ? nil : 2),
                        tabs: [], controls: clickedSavePDF ? [] : sheetControls,
                        runningApps: ["Xcode"], installedApps: [], frontPID: 502, frontWindowID: 5020, sceneRevision: clickedSavePDF ? 2 : 1
                    )
                },
                readScreen: { _ in
                    [
                        .init(id: 1, text: "Print", pos: "menu", scope: "menu", x: 520, y: 500),
                        .init(id: 2, text: "Save as PDF…", pos: "menu", scope: "menu", x: 180, y: 540)
                    ]
                },
                execute: { call, _, _ in
                    idDispatches += 1
                    if case .click(let t, _, _, let cid) = call, cid == "c1", t.contains("PDF") {
                        clickedSavePDF = true
                        return "Clicked Save as PDF…"
                    }
                    preconditionFailure("Mismatched click leaked to writer: \(call)")
                },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await idLoop.run("Save this as PDF", server: .m5, runtime: idRT, useLocalGemma: false)
            precondition(idDispatches == 0 || clickedSavePDF, "Zero mismatched writes allowed; only exact Save as PDF match may dispatch")
            _ = sheetControls // silence mutability warning if any

            //   4. Visual grounding relevance: utterance "print this document into PDF" + query "PDF dropdown menu"
            //      returning label "Print" MUST BE REJECTED (full utterance word "print" must NOT rescue it!).
            let pdfVisLoop = VoiceAgentLoop()
            var pdfVisTurn = 0
            var sawPrintRejected = false
            pdfVisLoop.transport = { body, _ in
                pdfVisTurn += 1
                let s = String(data: body, encoding: .utf8) ?? ""
                if s.contains("saw unrelated label") && s.contains("Print") {
                    sawPrintRejected = true
                }
                if pdfVisTurn == 1 {
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"look_at_screen\",\"query\":\"PDF dropdown menu\",\"region\":\"bottom\",\"done\":false}"}}]}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"message\":\"Did not locate PDF dropdown.\"}"}}]}"#.utf8)
            }
            pdfVisLoop.localVision = { _, _, _ in
                AgentVisualFinding(found: true, label: "Print", xPct: 85, yPct: 88, reason: "Print button")
            }
            let pdfVisRT = AgentToolRuntime(
                observe: { _ in emptySnap },
                readScreen: { _ in [] },
                captureScreen: { _ in
                    AgentVisualFrame(jpegData: Data([0xFF, 0xD8]), width: 800, height: 600, bounds: CGRect(x: 0, y: 0, width: 800, height: 600), windowID: 1, pid: 1, appName: "Xcode", redactedCount: 0)
                },
                execute: { _, _, _ in preconditionFailure("Must never click rejected Print visual match") },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await pdfVisLoop.run("print this document into PDF", server: .m5, runtime: pdfVisRT, useLocalGemma: false)
            precondition(sawPrintRejected, "Visual query 'PDF dropdown menu' must reject 'Print' even when utterance says 'print this document into PDF'")

            //   5. Empty desktop scope switch clears prior window anchors so stale anchor #1 is blocked!
            let clearLoop = VoiceAgentLoop()
            var clearTurn = 0
            var clearDispatches = 0
            clearLoop.transport = { _, _ in
                clearTurn += 1
                switch clearTurn {
                case 1: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"read_screen\",\"done\":false}"}}]}"#.utf8)
                case 2: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"read_screen\",\"scope\":\"desktop\",\"done\":false}"}}]}"#.utf8)
                default: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Sidebar\",\"anchor_id\":1,\"done\":true}"}}]}"#.utf8)
                }
            }
            let clearRT = AgentToolRuntime(
                observe: { _ in emptySnap },
                readScreen: { _ in [.init(id: 1, text: "Sidebar", pos: "left", scope: "window", x: 50, y: 100)] },
                readDesktopScreen: { _ in [] },
                execute: { _, _, _ in clearDispatches += 1; return "ok" },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await clearLoop.run("Click Sidebar on desktop", server: .m5, runtime: clearRT, useLocalGemma: false)
            precondition(clearDispatches == 0, "Empty desktop OCR must clear prior window anchors; dispatches=\(clearDispatches)")

            //   6. A->B->A no-progress cycle guard stops alternating click->read_screen->click quickly!
            let cycleLoop = VoiceAgentLoop()
            var cycleTurn = 0
            cycleLoop.transport = { _, _ in
                cycleTurn += 1
                if cycleTurn % 2 == 1 {
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"PDF\",\"control_id\":\"c1\",\"done\":false}"}}]}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"read_screen\",\"done\":false}"}}]}"#.utf8)
            }
            let staticPDFSnap = AgentWorldSnapshot(
                frontApp: "Xcode", appProfile: "native", frontWindow: "Print",
                environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true),
                tabs: [], controls: [.init(id: "c1", label: "PDF", role: "AXMenuButton", container: "sheet", x: 150, y: 500)],
                runningApps: ["Xcode"], installedApps: [], frontPID: 503, frontWindowID: 5030, sceneRevision: 1
            )
            let cycleRT = AgentToolRuntime(
                observe: { _ in staticPDFSnap },
                readScreen: { _ in [.init(id: 1, text: "PDF", pos: "bottom left", scope: "window", x: 150, y: 500)] },
                execute: { _, _, _ in "Clicked PDF" },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await cycleLoop.run("Save as PDF", server: .m5, runtime: cycleRT, useLocalGemma: false)
            precondition(cycleTurn <= 4, "A->B->A no-progress cycle must halt cleanly instead of running 20 steps; turns=\(cycleTurn)")

            //   7. Delayed transition recheck (Screen Sharing): new window arrives while planner drafts
            //      negative reply -> host re-observes once and lets planner confirm connection!
            let delayLoop = VoiceAgentLoop()
            var delayTurn = 0
            var delayObsCount = 0
            var sawArrivedWindow = false
            delayLoop.transport = { body, _ in
                delayTurn += 1
                let s = String(data: body, encoding: .utf8) ?? ""
                if s.contains("remote-mac") { sawArrivedWindow = true }
                switch delayTurn {
                case 1: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"studio\",\"double_click\":true,\"control_id\":\"c1\",\"done\":false}"}}]}"#.utf8)
                case 2: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"message\":\"Could not confirm connection.\"}"}}]}"#.utf8)
                default: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"message\":\"Connected to remote-mac.\"}"}}]}"#.utf8)
                }
            }
            let delayRT = AgentToolRuntime(
                observe: { _ in
                    delayObsCount += 1
                    // Observation 1 (before) & 2 (immediate post-click): still All Connections.
                    // Observation 3 (delayed recheck before negative reply): remote window arrived!
                    let arrived = delayObsCount >= 3
                    return AgentWorldSnapshot(
                        frontApp: "Screen Sharing", appProfile: "native", frontWindow: arrived ? "remote-mac" : "All Connections",
                        environment: .init(readability: "readable", embeddedSurface: arrived, hasSheetOrDialog: false),
                        tabs: [], controls: arrived ? [] : [.init(id: "c1", label: "studio", role: "AXRow", container: "table", x: 150, y: 120)],
                        runningApps: ["Screen Sharing"], installedApps: [], frontPID: 504, frontWindowID: arrived ? 5041 : 5040, sceneRevision: arrived ? 2 : 1
                    )
                },
                readScreen: { _ in [] },
                execute: { _, _, _ in "Double-clicked studio" },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let delayOut = try await delayLoop.run("Connect to studio", server: .m5, runtime: delayRT, useLocalGemma: false)
            precondition(sawArrivedWindow, "Delayed transition recheck must surface newly arrived window before negative reply")
            if case .replied(let msg) = delayOut {
                precondition(msg.contains("remote-mac"), "Expected reply acknowledging remote-mac; got \(msg)")
            } else { preconditionFailure("Expected replied from delayLoop") }

            // 8l. WF5 Surface Owner vs Region, 36-Control Visual Anchor Preservation (6/6),
            //     Save Destination Prerequisite Guard, Cross-Surface Drag & Prompt-Echo Rejection:
            //   1. Sheet-owned sidebar row ("Downloads", owner="sheet", container="sidebar list") is ALLOWED
            //      while parent-window sidebar row ("Downloads", owner="window", container="sidebar list") is BLOCKED!
            let sheetSidebarSnap = AgentWorldSnapshot(
                frontApp: "Xcode", appProfile: "native", frontWindow: "Save",
                environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true, activeSurface: "sheet"),
                tabs: [],
                controls: [
                    .init(id: "c_parent_dl", label: "Downloads", role: "AXCell", container: "sidebar list", owner: "window", x: 100, y: 200),
                    .init(id: "c_sheet_dl", label: "Downloads", role: "AXCell", container: "sidebar list", owner: "sheet", x: 220, y: 260),
                    .init(id: "c_where", label: "Where:", role: "AXPopUpButton", container: "dialog", owner: "sheet", selectedValue: "tmp", x: 480, y: 220),
                    .init(id: "c_save", label: "Save", role: "AXButton", container: "dialog", owner: "sheet", x: 700, y: 650, isDefault: true)
                ],
                runningApps: ["Xcode"], installedApps: []
            )
            precondition(VoiceAgentLoop.modalScopeViolation(call: .click(target: "Downloads", doubleClick: false, anchorID: nil, controlID: "c_sheet_dl"), snapshot: sheetSidebarSnap) == nil,
                         "Sheet-owned sidebar Downloads MUST be allowed inside Save dialog")
            precondition(VoiceAgentLoop.modalScopeViolation(call: .click(target: "Downloads", doubleClick: false, anchorID: nil, controlID: "c_parent_dl"), snapshot: sheetSidebarSnap) != nil,
                         "Parent-window sidebar Downloads behind active sheet MUST remain blocked")

            //   2. Save destination prerequisite guard: premature Save while Where: == "tmp" is BLOCKED (0 writes),
            //      then selecting sheet-owned Downloads updates Where: to "Downloads", then Save succeeds!
            let destLoop = VoiceAgentLoop()
            var destSelected = "tmp"
            var destSaveDispatches = 0
            var destDownloadsDispatches = 0
            var destTurn = 0
            destLoop.transport = { _, _ in
                destTurn += 1
                switch destTurn {
                case 1: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"control_id\":\"c_save\",\"done\":true}"}}]}"#.utf8)
                case 2: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"control_id\":\"c_sheet_dl\",\"done\":false}"}}]}"#.utf8)
                default: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"control_id\":\"c_save\",\"done\":true}"}}]}"#.utf8)
                }
            }
            var destClosed = false
            let destRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Xcode", appProfile: "native", frontWindow: destClosed ? "README.md" : "Save",
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: !destClosed, activeSurface: destClosed ? nil : "sheet"),
                        tabs: [],
                        controls: destClosed ? [] : [
                            .init(id: "c_sheet_dl", label: "Downloads", role: "AXCell", container: "sidebar list", owner: "sheet", x: 220, y: 260),
                            .init(id: "c_where", label: "Where:", role: "AXPopUpButton", container: "dialog", owner: "sheet", selectedValue: destSelected, x: 480, y: 220),
                            .init(id: "c_save", label: "Save", role: "AXButton", container: "dialog", owner: "sheet", x: 700, y: 650, isDefault: true)
                        ],
                        runningApps: ["Xcode"], installedApps: [], frontPID: 601, frontWindowID: 6010, sceneRevision: destClosed ? 3 : (destSelected == "Downloads" ? 2 : 1)
                    )
                },
                readScreen: { _ in [] },
                execute: { call, _, _ in
                    if case .click(_, _, _, let cid) = call {
                        if cid == "c_sheet_dl" {
                            destDownloadsDispatches += 1
                            destSelected = "Downloads"
                            return "Clicked Downloads"
                        }
                        if cid == "c_save" {
                            precondition(destSelected == "Downloads", "Premature Save must NEVER execute while Where: is \(destSelected)")
                            destSaveDispatches += 1
                            destClosed = true
                            return "Clicked Save"
                        }
                    }
                    return "ok"
                },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await destLoop.run("Save PDF to Downloads", server: .m5, runtime: destRT, useLocalGemma: false)
            precondition(destDownloadsDispatches == 1 && destSaveDispatches == 1 && destClosed,
                         "Destination guard must block premature Save while tmp, allow Downloads, then allow Save; dl=\(destDownloadsDispatches) save=\(destSaveDispatches)")

            //   3. Separate raw observation freshness from prompt projection (6/6 fix):
            //      At 36 controls (compacted to 28 for Qwen), #901 minted by Vision MUST survive on a stable screen
            //      and click successfully, while a real 1-control label change MUST invalidate #901!
            let stable36Loop = VoiceAgentLoop()
            var stable36Turn = 0
            var stable36Clicked901 = false
            stable36Loop.transport = { _, _ in
                stable36Turn += 1
                if stable36Turn == 1 {
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"look_at_screen\",\"query\":\"Export\",\"region\":\"full\",\"done\":false}"}}]}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Export\",\"anchor_id\":901,\"done\":true}"}}]}"#.utf8)
            }
            stable36Loop.localVision = { _, _, _ in
                AgentVisualFinding(found: true, label: "Export", xPct: 85, yPct: 90, reason: "Export button")
            }
            let controls36: [AgentWorldSnapshot.ControlItem] = (1...36).map { i in
                .init(id: "c\(i)", label: "Option \(i)", role: "AXButton", container: "window", owner: "window", x: 100 + i * 10, y: 200)
            }
            let stable36RT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Preview", appProfile: "native", frontWindow: "Report",
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
                        tabs: [], controls: controls36, runningApps: ["Preview"], installedApps: [],
                        frontPID: 602, frontWindowID: 6020, sceneRevision: 1
                    )
                },
                readScreen: { _ in [] },
                captureScreen: { _ in
                    AgentVisualFrame(jpegData: Data([0xFF, 0xD8]), width: 1000, height: 800, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800), windowID: 6020, pid: 602, appName: "Preview", redactedCount: 0)
                },
                execute: { call, _, _ in
                    if case .click(_, _, let aid, _) = call, aid == 901 { stable36Clicked901 = true }
                    return "Clicked Export"
                },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await stable36Loop.run("Click Export", server: .m5, runtime: stable36RT, useLocalGemma: false)
            precondition(stable36Clicked901, "Visual anchor #901 MUST survive across steps on an unchanged 36-control screen (raw vs prompt snapshot separation)")

            //   4. Cross-surface drag parsing, zero-length drag rejection, separate desktop/window OCR pools,
            //      and VLM prompt-echo / unverified centered desktop rejection!
            precondition(AgentToolCall.parse(raw: #"{"tool":"drag","from_anchor_id":501,"to_control_id":"c12"}"#)
                         == .drag(fromAnchorID: 501, toControlID: "c12"),
                         "Cross-surface drag from_anchor_id -> to_control_id must parse cleanly")
            let dragLoop = VoiceAgentLoop()
            var dragTurn = 0
            var zeroDragDispatched = false
            var crossDragDispatched = false
            var echoRejected = false
            dragLoop.transport = { body, _ in
                dragTurn += 1
                let s = String(data: body, encoding: .utf8) ?? ""
                if s.contains("saw unrelated label") { echoRejected = true }
                switch dragTurn {
                case 1: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"look_at_screen\",\"query\":\"PSE document\",\"scope\":\"desktop\",\"done\":false}"}}]}"#.utf8)
                case 2: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"drag\",\"from_x_pct\":50,\"from_y_pct\":50,\"to_x_pct\":50,\"to_y_pct\":50,\"done\":false}"}}]}"#.utf8)
                case 3: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"read_screen\",\"scope\":\"desktop\",\"done\":false}"}}]}"#.utf8)
                case 4: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"read_screen\",\"scope\":\"window\",\"done\":false}"}}]}"#.utf8)
                default: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"drag\",\"from_anchor_id\":501,\"to_anchor_id\":1,\"done\":true}"}}]}"#.utf8)
                }
            }
            dragLoop.localVision = { _, _, _ in
                // Prompt-echo + unverified centered desktop hallucination!
                AgentVisualFinding(found: true, label: "PSE is still on desktop, move it to Organized", xPct: 50.0, yPct: 50.0, reason: "Centered echo")
            }
            let dragRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Finder", appProfile: "native", frontWindow: "Organized",
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false, desktopExposedPct: 50),
                        tabs: [], controls: [], runningApps: ["Finder"], installedApps: [],
                        frontPID: 603, frontWindowID: 6030, sceneRevision: 1
                    )
                },
                readScreen: { _ in [.init(id: 1, text: "Organized", pos: "center", scope: "window", x: 500, y: 400)] },
                readDesktopScreen: { _ in [.init(id: 501, text: "PSE bill.pdf", pos: "desktop right", scope: "desktop", x: 2400, y: 500)] },
                captureDesktopScreen: { _ in
                    AgentVisualFrame(jpegData: Data([0xFF, 0xD8]), width: 2560, height: 1440, bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440), windowID: 0, pid: 0, appName: "Desktop", redactedCount: 0)
                },
                execute: { call, snap, _ in
                    if case .drag(_, _, _, _, let fa, _, let ta, _) = call {
                        if fa == nil && ta == nil { zeroDragDispatched = true }
                        if fa == 501 && ta == 1 {
                            let hasBoth = (snap.screenText ?? []).contains(where: { $0.id == 501 })
                                && (snap.screenText ?? []).contains(where: { $0.id == 1 })
                            precondition(hasBoth, "Cross-surface drag snapshot must retain BOTH desktop (#501) and window (#1) anchor pools")
                            crossDragDispatched = true
                        }
                    }
                    return "Dragged"
                },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await dragLoop.run("PSE is still on desktop, move it to Organized", server: .m5, runtime: dragRT, useLocalGemma: false)
            precondition(echoRejected, "VLM prompt-echo / centered desktop hallucination must be rejected")
            precondition(!zeroDragDispatched, "Zero-length (50%,50%->50%,50%) drag must be blocked before dispatch")
            precondition(crossDragDispatched, "Cross-surface drag from desktop #501 to window #1 must dispatch with both pools intact")
        }

        // (8m) Pre-release polish: TCC-unreadable directory distinction in defaultVerifySavedFileOutcome
        //      + long multi-object commands (> 7 words) bypass wasted single-click literal fast-path probing.
        do {
            let missingDir = FileManager.default.temporaryDirectory.appendingPathComponent("anemll-nonexistent-\(UUID().uuidString)", isDirectory: true)
            let unreadable = VoiceAgentLoop.defaultVerifySavedFileOutcome(expectedName: "Untitled.pdf", folderHint: nil, since: Date().addingTimeInterval(-5), searchDirectories: [missingDir])
            precondition(unreadable.artifact == nil && unreadable.readableDirectoryCount == 0,
                         "Unreadable/denied directory must report readableDirectoryCount == 0 so TCC denial never causes a false missing-file error")

            let emptyDir = FileManager.default.temporaryDirectory.appendingPathComponent("anemll-empty-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: emptyDir) }
            let readableEmpty = VoiceAgentLoop.defaultVerifySavedFileOutcome(expectedName: "Untitled.pdf", folderHint: nil, since: Date().addingTimeInterval(-5), searchDirectories: [emptyDir])
            precondition(readableEmpty.artifact == nil && readableEmpty.readableDirectoryCount == 1,
                         "Readable empty directory must report readableDirectoryCount == 1 so true missing-file failures are caught")

            let longLoop = VoiceAgentLoop()
            longLoop.balancedJeffFastPathOverride = true
            var localIntentCalled = false
            var jeffCalled = false
            longLoop.localPlanner = { _ in localIntentCalled = true; return #"{"intent":"activate","literal":false,"name":"","region":""}"# }
            longLoop.parallelJeffChooser = { _, _, _, _ in jeffCalled = true; return JeffChooser.Choice(index: 0, confidence: 0.9, modelMilliseconds: 40) }
            longLoop.transport = { _, _ in Data(#"{"choices":[{"message":{"content":"{\"tool\":\"done\",\"reply\":\"Checked.\"}"}}]}"#.utf8) }
            let longRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Finder", appProfile: "native", frontWindow: "Organized",
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
                        tabs: [],
                        controls: [.init(id: "c1", label: "Misc", role: "AXIcon", container: "icon grid", owner: "window", x: 350, y: 170)],
                        runningApps: ["Finder"], installedApps: [],
                        frontPID: 604, frontWindowID: 6040, sceneRevision: 1
                    )
                },
                readScreen: { _ in [] },
                execute: { _, _, _ in "OK" },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await longLoop.run("there is PSE document on desktop move it to misc folder", server: .m5, runtime: longRT, useLocalGemma: false)
            precondition(!localIntentCalled,
                         "Long >7-word multi-object command must skip single-click literal fast-path probe")
        }

        // (8n) Media scrub reliability: timestamp visual label rule, local unsnapped-hallucination
        //      escalation to remote VL, and blind click_at block after failed/rejected visual locate.
        do {
            precondition(VoiceAgentLoop.isMediaTimestampLabel("0:15 / 2:20"), "Timestamp range must be recognized")
            precondition(VoiceAgentLoop.isMediaTimestampLabel("2:00:01"), "H:MM:SS timestamp must be recognized")
            precondition(!VoiceAgentLoop.isMediaTimestampLabel("Subscribe"), "Plain word must not be treated as media timestamp")
            precondition(!VoiceAgentLoop.isUnrelatedVisualLabel(
                label: "0:15 / 2:20", query: "video timeline progress bar",
                utterance: "scrub to the middle", effectiveScope: "window",
                snapped: true, xPct: 40, yPct: 62
            ), "OCR-snapped media timestamp must NOT be rejected as unrelated")
            precondition(VoiceAgentLoop.isUnrelatedVisualLabel(
                label: "2:00:01", query: "video timeline progress bar",
                utterance: "scrub to the middle", effectiveScope: "window",
                snapped: false, xPct: 50, yPct: 88
            ), "Unsnapped hallucinated timestamp must still be rejected as unrelated")

            let scrubLoop = VoiceAgentLoop()
            var scrubTurn = 0
            var blindClickDispatched = false
            var seekKeyDispatched = false
            var remoteVisionCalled = false
            scrubLoop.localVision = { _, _, _ in
                // Local Gemma Vision hallucinates "2:00:01" at default (50%, 88%) unsnapped!
                AgentVisualFinding(found: true, label: "2:00:01", xPct: 50.0, yPct: 88.0, reason: "Hallucinated bar")
            }
            scrubLoop.transport = { body, _ in
                let s = String(data: body, encoding: .utf8) ?? ""
                if s.contains("image_url") {
                    remoteVisionCalled = true
                    return Data(#"{"choices":[{"message":{"content":"{\"found\":false,\"label\":\"\",\"x_pct\":null,\"y_pct\":null,\"reason\":\"Timeline hidden\"}"}}]}"#.utf8)
                }
                scrubTurn += 1
                switch scrubTurn {
                case 1: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"set_slider\",\"percent\":50,\"target\":\"seek\",\"done\":false}"}}]}"#.utf8)
                case 2: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"look_at_screen\",\"query\":\"video timeline progress bar\",\"region\":\"bottom\",\"done\":false}"}}]}"#.utf8)
                case 3: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click_at\",\"x_pct\":50,\"y_pct\":88,\"done\":false}"}}]}"#.utf8)
                default: return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"press_key\",\"keys\":[\"5\"],\"done\":true}"}}]}"#.utf8)
                }
            }
            let scrubRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Google Chrome", appProfile: "browser", frontWindow: "Meet Skydive - YouTube",
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
                        tabs: [.init(index: 1, title: "Meet Skydive - YouTube", active: true)],
                        controls: [], runningApps: ["Google Chrome"], installedApps: [],
                        frontPID: 705, frontWindowID: 7050, sceneRevision: 1
                    )
                },
                readScreen: { _ in [] },
                captureScreen: { _ in
                    AgentVisualFrame(
                        jpegData: Data([0xFF, 0xD8]), width: 1200, height: 800,
                        bounds: CGRect(x: 0, y: 0, width: 1200, height: 800),
                        windowID: 7050, pid: 705, appName: "Google Chrome", redactedCount: 0,
                        verifyPoint: { _, _, _ in .noText }
                    )
                },
                execute: { call, _, _ in
                    switch call {
                    case .setSlider:
                        throw VoiceFailure("No exposed AXSlider found in Google Chrome.")
                    case .clickAt:
                        blindClickDispatched = true
                        return "Clicked"
                    case .pressKey(let keys, _):
                        if keys == ["5"] { seekKeyDispatched = true }
                        return "Pressed 5"
                    default:
                        return "OK"
                    }
                },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await scrubLoop.run("scrub to the middle", server: .m5, runtime: scrubRT, useLocalGemma: false)
            precondition(remoteVisionCalled, "Unsnapped unrelated local Vision hallucination must escalate to remote VL")
            precondition(!blindClickDispatched, "Blind click_at after failed visual locate must be blocked before dispatch")
            precondition(seekKeyDispatched, "Fallback keyboard seek press_key([\"5\"]) must execute cleanly")
        }

        // (8o) Single-intent latency optimization: instant "open the <app>", fullscreen verification,
        //      and structural single-intent auto-completion (dropping redundant Step-2 "Done" Qwen calls)
        //      without ever prematurely stopping on intermediate menus, text fields, or open sheets.
        do {
            let fakeResolve: (String) -> String? = { $0 == "rex" ? "Rex" : nil }
            precondition(VoiceAgentLoop.instantCommandBeforeObserve("Open the rex", resolveApp: fakeResolve) == .openApp(name: "Rex"),
                         "Exact 'open the <app>' must resolve on the zero-LLM instant layer")
            precondition(VoiceAgentLoop.instantCommandBeforeObserve("Open the tab", resolveApp: fakeResolve) == nil,
                         "Reserved noun 'open the tab' must not resolve as an app")

            // 1. "Exit fullscreen" with Qwen returning done:false completes in exactly 1 Qwen call!
            let fsLoop = VoiceAgentLoop()
            var fsCalls = 0
            var fsExited = false
            fsLoop.transport = { _, _ in
                fsCalls += 1
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"press_menu\",\"path\":[\"View\",\"Exit Full Screen\"],\"done\":false}"}}]}"#.utf8)
            }
            let fsRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Google Chrome", appProfile: "browser", frontWindow: "Meet Skydive - YouTube",
                        frontFullscreen: !fsExited, spaceEpoch: fsExited ? 2 : 1,
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
                        tabs: [.init(index: 1, title: "Meet Skydive - YouTube", active: true)],
                        controls: [], runningApps: ["Google Chrome"], installedApps: [],
                        frontPID: 801, frontWindowID: 8010, sceneRevision: fsExited ? 2 : 1
                    )
                },
                readScreen: { _ in [] },
                execute: { _, _, _ in fsExited = true; return "Ran Exit Full Screen" },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await fsLoop.run("Exit fullscreen", server: .m5, runtime: fsRT, useLocalGemma: false)
            precondition(fsCalls == 1, "Verified single-intent 'Exit fullscreen' must auto-complete in 1 Qwen call (got \(fsCalls))")

            // 2. Negative safety checks: intermediate unaligned click, text-field click, and newly opened
            //    sheet MUST NOT auto-complete!
            let beforeSnap = AgentWorldSnapshot(
                frontApp: "Preview", appProfile: "native", frontWindow: "Doc.pdf",
                environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
                tabs: [],
                controls: [
                    .init(id: "c1", label: "File", role: "AXMenuButton", container: "toolbar", owner: "window", x: 50, y: 30),
                    .init(id: "c2", label: "Search", role: "AXSearchField", container: "toolbar", owner: "window", x: 200, y: 30),
                    .init(id: "c3", label: "Export", role: "AXButton", container: "toolbar", owner: "window", x: 300, y: 30)
                ],
                runningApps: ["Preview"], installedApps: [],
                frontPID: 802, frontWindowID: 8020, sceneRevision: 1
            )
            let afterControlsChanged = AgentWorldSnapshot(
                frontApp: "Preview", appProfile: "native", frontWindow: "Doc.pdf",
                environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
                tabs: [],
                controls: [.init(id: "c9", label: "Done", role: "AXButton", container: "toolbar", owner: "window", x: 100, y: 30)],
                runningApps: ["Preview"], installedApps: [],
                frontPID: 802, frontWindowID: 8020, sceneRevision: 2
            )
            let afterSheetOpened = AgentWorldSnapshot(
                frontApp: "Preview", appProfile: "native", frontWindow: "Export",
                environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: true),
                tabs: [], controls: [], runningApps: ["Preview"], installedApps: [],
                frontPID: 802, frontWindowID: 8020, sceneRevision: 2
            )
            precondition(!VoiceAgentLoop.shouldAutoCompleteSingleIntent(
                call: .click(target: "File", doubleClick: false, anchorID: nil, controlID: "c1"),
                utterance: "Export PDF", before: beforeSnap, after: afterControlsChanged,
                stepVerified: true, hasPendingChecklist: false, isQuestion: false, actionsCompleted: 1
            ), "Unaligned intermediate menu button click must NEVER auto-complete")
            precondition(!VoiceAgentLoop.shouldAutoCompleteSingleIntent(
                call: .click(target: "Search", doubleClick: false, anchorID: nil, controlID: "c2"),
                utterance: "Search", before: beforeSnap, after: afterControlsChanged,
                stepVerified: true, hasPendingChecklist: false, isQuestion: false, actionsCompleted: 1
            ), "Clicking an AXSearchField must NEVER auto-complete")
            precondition(!VoiceAgentLoop.shouldAutoCompleteSingleIntent(
                call: .click(target: "Export", doubleClick: false, anchorID: nil, controlID: "c3"),
                utterance: "Export", before: beforeSnap, after: afterSheetOpened,
                stepVerified: true, hasPendingChecklist: false, isQuestion: false, actionsCompleted: 1
            ), "Action that opened a modal sheet/dialog must NEVER auto-complete")

            // 3. Bare "scroll" hits instant layer; "Open X" with open_url(done:false) auto-completes in 1 call;
            //    stale/overflowing cross-turn session prefix resets and retries cleanly on the SAME server!
            precondition(VoiceAgentLoop.instantCommandBeforeObserve("scroll") == .scroll(direction: "down", amount: "half"),
                         "Bare 'scroll' must execute on zero-LLM instant layer")
            let openXLoop = VoiceAgentLoop()
            var openXCalls = 0
            openXLoop.transport = { _, _ in
                openXCalls += 1
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"open_url\",\"url\":\"https://x.com\",\"done\":false}"}}]}"#.utf8)
            }
            let openXRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Safari", appProfile: "browser", frontWindow: "Start Page",
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
                        tabs: [], controls: [], runningApps: ["Safari"], installedApps: [],
                        frontPID: 803, frontWindowID: 8030, sceneRevision: 1
                    )
                },
                readScreen: { _ in [] },
                execute: { _, _, _ in "Opened x.com in Safari." },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await openXLoop.run("Open X", server: .m5, runtime: openXRT, useLocalGemma: false)
            precondition(openXCalls == 1, "Single-intent 'Open X' with open_url(done:false) must finish in 1 Qwen call (got \(openXCalls))")

            // Simulate overflowing session prefix on turn 2: first request with >2 messages throws,
            // loop must clear session prefix and retry fresh (2 messages) on the SAME server!
            var resetRetriedFresh = false
            openXLoop.transport = { body, _ in
                let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let msgs = (obj["messages"] as? [[String: Any]]) ?? []
                if msgs.count > 2 {
                    throw NSError(domain: "ForgeTest", code: 400, userInfo: [NSLocalizedDescriptionKey: "context overflow"])
                }
                resetRetriedFresh = true
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"open_url\",\"url\":\"https://x.com\",\"done\":true}"}}]}"#.utf8)
            }
            let retryOutcome = try await openXLoop.run("Open X", server: .m5, runtime: openXRT, useLocalGemma: false)
            if case .replied = retryOutcome {
                precondition(resetRetriedFresh, "Overflowing session prefix must reset and retry fresh on same Qwen server")
            } else {
                preconditionFailure("Expected .replied after fresh session reset retry; got \(retryOutcome)")
            }
        }

        // (8p) Pass 3 latency & UX fixes: fast post-Whisper dispatch tiers, no Whisper-rejected
        //      noise to planner, "Select Safari"/"Escape"/"Full screen" 1-call completion,
        //      no wasted Step-3 delayed_transition_recheck on positive replies, and exact visible
        //      control precedence over partial-match installed_apps.
        do {
            // 1. VoiceControl.whisperFastPause tiers (saves 0.5-0.8s after Whisper final)
            var ep45 = VoiceEndpoint()
            ep45.add(seconds: 0.40, voiced: true)
            ep45.add(seconds: 0.45, voiced: false)
            var ep70 = VoiceEndpoint()
            ep70.add(seconds: 0.40, voiced: true)
            ep70.add(seconds: 0.70, voiced: false)
            let fakeInstant: (String) -> AgentToolCall? = { txt in
                VoiceAgentLoop.instantCommandBeforeObserve(txt, resolveApp: { $0 == "rex" ? "Rex" : nil })
            }
            let rScroll = WhisperReading(id: "1", transcript: "scroll up", confidence: 0.85, silence: 0.05)
            precondition(VoiceControl.whisperFastPause(text: "scroll up", reading: rScroll, timing: ep45, installed: { _ in false }, resolveInstant: fakeInstant)?.tier == 1,
                         "Exact instant gesture must dispatch at quiet=0.45s (Tier 1)")
            let rOpen = WhisperReading(id: "2", transcript: "open rex", confidence: 0.85, silence: 0.05)
            precondition(VoiceControl.whisperFastPause(text: "open rex", reading: rOpen, timing: ep45, installed: { $0 == "rex" }, resolveInstant: fakeInstant) == nil,
                         "Exact open <app> must wait past 0.45s so compound clauses aren't clipped")
            precondition(VoiceControl.whisperFastPause(text: "open rex", reading: rOpen, timing: ep70, installed: { $0 == "rex" }, resolveInstant: fakeInstant)?.tier == 2,
                         "Exact open <app> must dispatch at quiet=0.70s (Tier 2)")
            let rChat = WhisperReading(id: "3", transcript: "click on chat", confidence: 0.86, silence: 0.05)
            precondition(VoiceControl.whisperFastPause(text: "click on chat", reading: rChat, timing: ep70, installed: { _ in false }, resolveInstant: fakeInstant)?.tier == 3,
                         "High-confidence non-trailing command must dispatch at quiet=0.70s (Tier 3)")
            let rTrailing = WhisperReading(id: "4", transcript: "open Safari and", confidence: 0.86, silence: 0.05)
            precondition(VoiceControl.whisperFastPause(text: "open Safari and", reading: rTrailing, timing: ep70, installed: { _ in false }, resolveInstant: fakeInstant) == nil,
                         "Trailing connector utterance must wait for full VoiceEndpoint.requestPause")
            let rLowConf = WhisperReading(id: "5", transcript: "click on chat", confidence: 0.58, silence: 0.05)
            precondition(VoiceControl.whisperFastPause(text: "click on chat", reading: rLowConf, timing: ep70, installed: { _ in false }, resolveInstant: fakeInstant) == nil,
                         "Mid-confidence (<0.65) command must wait for full VoiceEndpoint.requestPause")
            let rNoise = WhisperReading(id: "6", transcript: "anemll, forge, Safari", confidence: 0.46, silence: 0.10)
            precondition(VoiceControl.whisperFastPause(text: "anemll, forge, Safari", reading: rNoise, timing: ep70, installed: { _ in false }, resolveInstant: fakeInstant) == nil,
                         "Whisper-rejected unreliable speech must never fast-dispatch")

            // 2. openAppHasResidualGoal: "Select Safari" & 2-word "open X" -> false; multi-step -> true
            precondition(!VoiceAgentLoop.openAppHasResidualGoal(appName: "Safari", utterance: "Select Safari"),
                         "'Select Safari' must not be treated as having a residual multi-step goal")
            precondition(!VoiceAgentLoop.openAppHasResidualGoal(appName: "Xcode", utterance: "open X"),
                         "2-word 'open X' matching prefix of Xcode must not trigger compound_continue")
            precondition(VoiceAgentLoop.openAppHasResidualGoal(appName: "Screen Sharing", utterance: "Use Screen Sharing to connect to M6"),
                         "Multi-step 'Use Screen Sharing to connect to M6' must still report residual goal")

            // 3. shouldAutoCompleteSingleIntent for Escape & Full screen (via green Zoom button)
            let beforeZoom = AgentWorldSnapshot(
                frontApp: "Screen Sharing", appProfile: "remote_desktop", frontWindow: "remote-mac.local",
                frontFullscreen: false, spaceEpoch: 2,
                environment: .init(readability: "not_readable", embeddedSurface: true, hasSheetOrDialog: false),
                tabs: [],
                controls: [.init(id: "c2", label: "Zoom", role: "AXButton", container: "titlebar", owner: "window", x: 50, y: 15)],
                runningApps: ["Screen Sharing"], installedApps: [],
                frontPID: 810, frontWindowID: 8100, sceneRevision: 1
            )
            let afterZoom = AgentWorldSnapshot(
                frontApp: "Screen Sharing", appProfile: "remote_desktop", frontWindow: "remote-mac.local",
                frontFullscreen: true, spaceEpoch: 3,
                environment: .init(readability: "not_readable", embeddedSurface: true, hasSheetOrDialog: false),
                tabs: [], controls: [], runningApps: ["Screen Sharing"], installedApps: [],
                frontPID: 810, frontWindowID: 8100, sceneRevision: 2
            )
            precondition(VoiceAgentLoop.shouldAutoCompleteSingleIntent(
                call: .click(target: "Zoom", doubleClick: false, anchorID: nil, controlID: "c2"),
                utterance: "Full screen", before: beforeZoom, after: afterZoom,
                stepVerified: true, hasPendingChecklist: false, isQuestion: false, actionsCompleted: 1
            ), "Clicking Zoom button that enters fullscreen/new Space must auto-complete 'Full screen' in 1 call")
            precondition(VoiceAgentLoop.shouldAutoCompleteSingleIntent(
                call: .pressKey(keys: ["escape"]),
                utterance: "Escape", before: beforeZoom, after: beforeZoom,
                stepVerified: true, hasPendingChecklist: false, isQuestion: false, actionsCompleted: 1
            ), "Single 'Escape' key press must auto-complete in 1 call")
            precondition(!VoiceAgentLoop.shouldAutoCompleteSingleIntent(
                call: .pressKey(keys: ["cmd", "p"]),
                utterance: "Print", before: beforeZoom, after: beforeZoom,
                stepVerified: true, hasPendingChecklist: false, isQuestion: false, actionsCompleted: 1
            ), "Dialog opener cmd+p must NEVER auto-complete")

            // 4. Positive .reply after an .observed click must NOT trigger wasted Step-3 delayed_transition_recheck
            let recheckLoop = VoiceAgentLoop()
            var recheckCalls = 0
            var observeCount = 0
            recheckLoop.transport = { _, _ in
                recheckCalls += 1
                if recheckCalls == 1 {
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Chat\",\"control_id\":\"c57\",\"done\":false}"}}]}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"The Grok chat panel is now open.\",\"done\":true}"}}]}"#.utf8)
            }
            let recheckRT = AgentToolRuntime(
                observe: { _ in
                    observeCount += 1
                    // Bump sceneRevision on later observations to simulate live SPA page churn
                    return AgentWorldSnapshot(
                        frontApp: "Safari", appProfile: "browser", frontWindow: "Home / X",
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
                        tabs: [.init(index: 1, title: "Home / X", active: true)],
                        controls: [.init(id: "c57", label: "Chat", role: "AXLink", container: "web page", owner: "window", x: 100, y: 300)],
                        runningApps: ["Safari"], installedApps: [],
                        frontPID: 811, frontWindowID: 8110, sceneRevision: observeCount
                    )
                },
                readScreen: { _ in [] },
                execute: { _, _, _ in "Clicked Chat" },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await recheckLoop.run("click on chat", server: .m5, runtime: recheckRT, useLocalGemma: false)
            precondition(recheckCalls <= 2, "Positive reply after click must NOT waste a 3rd Qwen call via delayed_transition_recheck (got \(recheckCalls))")

            // 5. compactForQwenPlanner: exact visible control "Chat" prevents partial-match "Anemll chat" promotion
            let manyApps = (1...18).map { "App\($0)" } + ["Anemll chat"]
            let chatSnap = AgentWorldSnapshot(
                frontApp: "Safari", appProfile: "browser", frontWindow: "Home / X",
                environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
                tabs: [],
                controls: [.init(id: "c53", label: "Chat", role: "AXLink", container: "web page", owner: "window", x: 100, y: 300)],
                runningApps: ["Safari"], installedApps: manyApps,
                frontPID: 812, frontWindowID: 8120, sceneRevision: 1
            )
            let compacted = VoiceAgentLoop.compactForQwenPlanner(chatSnap, query: "Open chat")
            precondition(compacted.installedApps.first != "Anemll chat",
                         "Partial-match multi-word app 'Anemll chat' must not be promoted when exact visible control 'Chat' exists")
        }

        // (8q) Doom Scroll immediate voice controls ("slow"/"fast"/"don't scroll"/"stop"),
        //      clicking Yes/No UI buttons while hands-free voiceSession is active,
        //      borderline instant commands ("Doom scroll" at 47-53%), query-preserving menu compaction
        //      (Screen Sharing Connections > m6), SPA click single-intent completion, press_menu done,
        //      and no auto-OCR/Vision cascade on clarifying replies over partial pages with controls.
        do {
            let uiSuite = "com.anemll.tests.doom-yes-\(UUID().uuidString)"
            let uiDefaults = UserDefaults(suiteName: uiSuite)!
            defer { uiDefaults.removePersistentDomain(forName: uiSuite) }
            let vc = VoiceControl(whisper: nil, labelWorker: nil, preferences: uiDefaults, currentEditor: { nil }) { _, _ in
                return "ok"
            }
            var emittedReplies: [String] = []
            vc.showReply = { text in emittedReplies.append(text) }

            // 1. Clicking Yes button via answerPending(approve: true) during active voiceSession
            //    MUST resolve the pending action instead of failing with "Unclear answer."
            var pendingExecuted = false
            vc.testConfigurePendingInVoiceSession {
                pendingExecuted = true
                return "Confirmed action executed."
            }
            precondition(vc.awaitingAnswer, "Pending confirmation must be armed")
            vc.answerPending(approve: true)
            for _ in 0..<40 where !pendingExecuted {
                try await Task.sleep(for: .milliseconds(25))
            }
            precondition(pendingExecuted, "Clicking Yes during active voiceSession must execute pending action (replies: \(emittedReplies))")
            precondition(!emittedReplies.contains(where: { $0.contains("Unclear answer") }),
                         "Clicking Yes must never reply 'Unclear answer. Nothing changed.'")

            // 2. Doom Scroll voice controls: "slow", "fast", "don't scroll", "stop"
            _ = vc.startAutoScroll(pid: 1, appName: "Safari", windowBounds: nil, direction: "down", speed: "medium")
            precondition(vc.isAutoScrolling, "Doom Scroll must be active")
            precondition(vc.handleAutoScrollVoice("slow", isPartial: false), "'slow' must adjust Doom Scroll speed instead of routing to Qwen")
            precondition(vc.status.contains("Slow"), "Expected status containing Slow after saying 'slow', got \(vc.status)")
            precondition(vc.handleAutoScrollVoice("fast", isPartial: false), "'fast' must speed up Doom Scroll")
            precondition(vc.status.contains("Medium"), "Expected status containing Medium after saying 'fast', got \(vc.status)")
            precondition(vc.handleAutoScrollVoice("don't scroll", isPartial: false), "'don't scroll' must stop active Doom Scroll")
            precondition(!vc.isAutoScrolling, "Doom Scroll must stop after 'don't scroll'")

            _ = vc.startAutoScroll(pid: 1, appName: "Safari", windowBounds: nil, direction: "down", speed: "medium")
            precondition(vc.handleAutoScrollVoice("Stop", isPartial: false), "'Stop' must stop active Doom Scroll")
            precondition(!vc.isAutoScrolling, "Doom Scroll must stop after 'Stop'")

            // 3. Borderline Whisper confidence (42-54%) accepts exact instant commands in one pass
            var ep48 = VoiceEndpoint()
            ep48.add(seconds: 0.40, voiced: true)
            ep48.add(seconds: 0.48, voiced: false)
            let rDoom53 = WhisperReading(id: "d1", transcript: "Doom scroll", confidence: 0.53, silence: 0.05)
            precondition(VoiceControl.borderlineInstantCommand(text: "Doom scroll", reading: rDoom53, voicedSeconds: 0.40, timing: ep48) != nil,
                         "Exact instant 'Doom scroll' at 53% confidence must be accepted in one pass")
            let rNoise46 = WhisperReading(id: "d2", transcript: "anemll, forge, Safari", confidence: 0.46, silence: 0.05)
            precondition(VoiceControl.borderlineInstantCommand(text: "anemll, forge, Safari", reading: rNoise46, voicedSeconds: 0.40, timing: ep48) == nil,
                         "Non-instant low-confidence noise must still be rejected")

            // 4. compactForQwenPlanner preserves query-matching menu items (e.g. Connections > m6)
            let manyMenus = (1...20).map { "File > Item \($0)" } + ["Connections > m6", "Connections > m4p"]
            let ssSnap = AgentWorldSnapshot(
                frontApp: "Screen Sharing", appProfile: "remote_desktop", frontWindow: "All Connections",
                environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
                tabs: [], controls: [], menus: manyMenus, runningApps: ["Screen Sharing"], installedApps: [],
                frontPID: 820, frontWindowID: 8200, sceneRevision: 1
            )
            let ssCompact = VoiceAgentLoop.compactForQwenPlanner(ssSnap, query: "using screen share connect to M6")
            precondition(ssCompact.menus.contains("Connections > m6"),
                         "compactForQwenPlanner must preserve query-matching menu 'Connections > m6' in top 12 menus")

            // 5. press_menu matching utterance target does NOT force compound_continue; Print still does
            precondition(!VoiceAgentLoop.isEarlyStepForCompoundGoal(
                call: .pressMenu(path: ["Connections", "m6"]),
                utterance: "Using Screen Sharing, stored connection connect to M6",
                actionsCompleted: 1
            ), "press_menu(['Connections', 'm6']) matching target 'M6' must trust done:true")
            precondition(VoiceAgentLoop.isEarlyStepForCompoundGoal(
                call: .pressMenu(path: ["File", "Print..."]),
                utterance: "Open File menu, print document as PDF",
                actionsCompleted: 1
            ), "Dialog opener press_menu(['File', 'Print...']) must still force continuation")

            // 6. SPA click single-intent auto-complete ("click on my profile" where Profile stays in sidebar
            //    and page DOM updates with a new control + new treeFingerprint)
            let spaBefore = AgentWorldSnapshot(
                frontApp: "Safari", appProfile: "browser", frontWindow: "Home / X",
                environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
                tabs: [.init(index: 1, title: "Home / X", active: true)],
                controls: [
                    .init(id: "c37", label: "Profile", role: "AXLink", container: "web page", owner: "window", x: 60, y: 400),
                    .init(id: "c38", label: "Home", role: "AXLink", container: "web page", owner: "window", x: 60, y: 200)
                ],
                runningApps: ["Safari"], installedApps: [],
                frontPID: 821, frontWindowID: 8210, sceneRevision: 1
            )
            let spaAfter = AgentWorldSnapshot(
                frontApp: "Safari", appProfile: "browser", frontWindow: "Home / X",
                environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
                tabs: [.init(index: 1, title: "Home / X", active: true)],
                controls: [
                    .init(id: "c37", label: "Profile", role: "AXLink", container: "web page", owner: "window", x: 60, y: 400),
                    .init(id: "c90", label: "Edit profile", role: "AXButton", container: "web page", owner: "window", x: 700, y: 260)
                ],
                runningApps: ["Safari"], installedApps: [],
                frontPID: 821, frontWindowID: 8210, sceneRevision: 2
            )
            precondition(VoiceAgentLoop.shouldAutoCompleteSingleIntent(
                call: .click(target: "Profile", doubleClick: false, anchorID: nil, controlID: "c37"),
                utterance: "click on my profile", before: spaBefore, after: spaAfter,
                stepVerified: true, hasPendingChecklist: false, isQuestion: false, actionsCompleted: 1
            ), "Verified SPA click with new control + treeFingerprint change must auto-complete in 1 call")

            // 7. Clarifying .reply on a partial-AX web page with visible controls must NOT auto-escalate to OCR/Vision
            let noCascadeLoop = VoiceAgentLoop()
            var noCascadeCalls = 0
            var ocrRanOnClarify = false
            noCascadeLoop.transport = { _, _ in
                noCascadeCalls += 1
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"Could you clarify what you want to slow down?\",\"done\":true}"}}]}"#.utf8)
            }
            let noCascadeRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Safari", appProfile: "browser", frontWindow: "Home / X",
                        environment: .init(readability: "partial", embeddedSurface: false, hasSheetOrDialog: false),
                        tabs: [.init(index: 1, title: "Home / X", active: true)],
                        controls: [.init(id: "c1", label: "Home", role: "AXLink", container: "web page", owner: "window", x: 60, y: 200)],
                        runningApps: ["Safari"], installedApps: [],
                        frontPID: 822, frontWindowID: 8220, sceneRevision: 1
                    )
                },
                readScreen: { _ in ocrRanOnClarify = true; return [.init(id: 1, text: "Home", x: 60, y: 200)] },
                execute: { _, _, _ in "OK" },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await noCascadeLoop.run("slow", server: .m5, runtime: noCascadeRT, useLocalGemma: false)
            precondition(noCascadeCalls == 1 && !ocrRanOnClarify,
                         "Clarifying reply on partial-AX page with visible controls must finish in 1 call without OCR/Vision cascade (calls=\(noCascadeCalls), ocr=\(ocrRanOnClarify))")

            // (8r) Pass 5 fixes: explicit "Click on chat" never promotes partial-match "Anemll chat" even when
            //      "Chat" is absent from AX controls; fresh OCR/Vision anchors survive live web treeFingerprint
            //      jitter on the immediately following click step; and dense partial_ax=1 SPA clicks finish in 1 call.
            let noChatControlsSnap = AgentWorldSnapshot(
                frontApp: "Google Chrome", appProfile: "browser", frontWindow: "Home / X",
                environment: .init(readability: "partial", embeddedSurface: false, hasSheetOrDialog: false),
                tabs: [], controls: [.init(id: "c1", label: "Home", role: "AXLink", container: "web page", owner: "window", x: 60, y: 200)],
                runningApps: ["Google Chrome"], installedApps: (1...18).map { "App\($0)" } + ["Anemll chat"],
                frontPID: 823, frontWindowID: 8230, sceneRevision: 1
            )
            let clickCompact = VoiceAgentLoop.compactForQwenPlanner(noChatControlsSnap, query: "Click on chat")
            precondition(clickCompact.installedApps.first != "Anemll chat",
                         "Explicit 'Click on chat' must never promote partial-match multi-word app 'Anemll chat' even when 'Chat' is not in AX controls")

            // Fresh OCR anchor survival across live X.com DOM jitter (changing treeFingerprint, same window title)
            let jitterLoop = VoiceAgentLoop()
            var jitterStep = 0
            var jitterObs = 0
            var clickedAnchor1 = false
            jitterLoop.transport = { _, _ in
                jitterStep += 1
                if jitterStep == 1 {
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"read_screen\",\"scope\":\"window\",\"done\":false}"}}]}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Chat\",\"anchor_id\":1,\"done\":true}"}}]}"#.utf8)
            }
            let jitterRT = AgentToolRuntime(
                observe: { _ in
                    jitterObs += 1
                    return AgentWorldSnapshot(
                        frontApp: "Google Chrome", appProfile: "browser", frontWindow: "Home / X",
                        environment: .init(readability: "partial", embeddedSurface: false, hasSheetOrDialog: false),
                        tabs: [.init(index: 1, title: "Home / X", active: true)],
                        controls: [.init(id: "c1", label: "Live post \(jitterObs)", role: "AXStaticText", container: "web page", owner: "window", x: 400, y: 200)],
                        runningApps: ["Google Chrome"], installedApps: [],
                        frontPID: 824, frontWindowID: 8240, sceneRevision: jitterObs
                    )
                },
                readScreen: { _ in [.init(id: 1, text: "Chat", x: 157, y: 318)] },
                execute: { call, _, _ in
                    if case .click(_, _, let aid, _) = call, aid == 1 { clickedAnchor1 = true }
                    return "Clicked Chat"
                },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await jitterLoop.run("Click on chat", server: .m5, runtime: jitterRT, useLocalGemma: false)
            precondition(clickedAnchor1, "Fresh OCR/Vision anchor #1 must survive live DOM treeFingerprint jitter on the next click step")

            // Dense partial_ax=1 SPA click ("Click on my profile" on X.com) auto-completes in 1 call
            let partialBefore = AgentWorldSnapshot(
                frontApp: "Google Chrome", appProfile: "browser", frontWindow: "Home / X",
                environment: .init(readability: "partial", embeddedSurface: false, hasSheetOrDialog: false),
                tabs: [.init(index: 1, title: "Home / X", active: true)],
                controls: [
                    .init(id: "c29", label: "Profile", role: "AXLink", container: "web page", owner: "window", x: 60, y: 400),
                    .init(id: "c30", label: "Home", role: "AXLink", container: "web page", owner: "window", x: 60, y: 200)
                ],
                runningApps: ["Google Chrome"], installedApps: [],
                frontPID: 825, frontWindowID: 8250, sceneRevision: 1
            )
            let partialAfter = AgentWorldSnapshot(
                frontApp: "Google Chrome", appProfile: "browser", frontWindow: "Home / X",
                environment: .init(readability: "partial", embeddedSurface: false, hasSheetOrDialog: false),
                tabs: [.init(index: 1, title: "Home / X", active: true)],
                controls: [
                    .init(id: "c29", label: "Profile", role: "AXLink", container: "web page", owner: "window", x: 60, y: 400),
                    .init(id: "c91", label: "Edit profile", role: "AXButton", container: "web page", owner: "window", x: 700, y: 260)
                ],
                runningApps: ["Google Chrome"], installedApps: [],
                frontPID: 825, frontWindowID: 8250, sceneRevision: 2
            )
            precondition(VoiceAgentLoop.shouldAutoCompleteSingleIntent(
                call: .click(target: "Profile", doubleClick: false, anchorID: nil, controlID: "c29"),
                utterance: "Click on my profile", before: partialBefore, after: partialAfter,
                stepVerified: true, hasPendingChecklist: false, isQuestion: false, actionsCompleted: 1
            ), "Dense partial_ax=1 SPA click with newly added control must auto-complete in 1 call")

            // (8s) Live Chrome fixes:
            //  1) Vision locate returning found=true with y_pct=nil triggers immediate OCR fallback so
            //     Qwen receives clickable screen_text anchors instead of guessing nonexistent IDs.
            //  2) Unrequested browser override ("browser":"Safari") while Google Chrome is active is
            //     stripped so open_url stays in Chrome unless the user explicitly named Safari.
            let noXYLoop = VoiceAgentLoop()
            var noXYStep = 0
            var noXYOCRCalled = false
            var noXYClickedAnchor = 0
            noXYLoop.transport = { _, _ in
                noXYStep += 1
                if noXYStep == 1 {
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"look_at_screen\",\"query\":\"Chat\",\"region\":\"full\",\"mode\":\"locate\",\"done\":false}"}}]}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Chat\",\"anchor_id\":7,\"done\":true}"}}]}"#.utf8)
            }
            noXYLoop.localVision = { _, _, _ in
                AgentVisualFinding(found: true, label: "Chat", xPct: 100.0, yPct: nil, reason: "Chat is visible on the left")
            }
            let noXYRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Google Chrome", appProfile: "browser", frontWindow: "Home / X",
                        environment: .init(readability: "partial", embeddedSurface: false, hasSheetOrDialog: false),
                        tabs: [.init(index: 1, title: "Home / X", active: true)],
                        controls: [], runningApps: ["Google Chrome"], installedApps: [],
                        frontPID: 826, frontWindowID: 8260, sceneRevision: 1
                    )
                },
                readScreen: { _ in
                    noXYOCRCalled = true
                    return [.init(id: 7, text: "Chat", x: 157, y: 318)]
                },
                captureScreen: { _ in
                    AgentVisualFrame(
                        jpegData: Data([0xFF, 0xD8]), width: 1200, height: 800,
                        bounds: CGRect(x: 0, y: 0, width: 1200, height: 800),
                        windowID: 8260, pid: 826, appName: "Google Chrome", redactedCount: 0
                    )
                },
                execute: { call, _, _ in
                    if case .click(_, _, let aid, _) = call { noXYClickedAnchor = aid ?? 0 }
                    return "Clicked Chat"
                },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await noXYLoop.run("click on chat", server: .m5, runtime: noXYRT, useLocalGemma: false)
            precondition(noXYOCRCalled && noXYClickedAnchor == 7,
                         "Vision locate with nil y_pct must fall back to OCR so Qwen clicks anchor #7 (ocr=\(noXYOCRCalled), clicked=\(noXYClickedAnchor))")

            let chromeBrowserLoop = VoiceAgentLoop()
            var receivedBrowser: String? = "UNSET"
            chromeBrowserLoop.transport = { _, _ in
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"open_url\",\"url\":\"https://www.youtube.com\",\"browser\":\"Safari\",\"done\":true}"}}]}"#.utf8)
            }
            let chromeRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Google Chrome", appProfile: "browser", frontWindow: "New Tab",
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
                        tabs: [.init(index: 1, title: "New Tab", active: true)],
                        controls: [], runningApps: ["Google Chrome"], installedApps: [],
                        frontPID: 827, frontWindowID: 8270, sceneRevision: 1
                    )
                },
                readScreen: { _ in [] },
                execute: { call, _, _ in
                    if case .openURL(_, let b) = call { receivedBrowser = b }
                    return "Opened YouTube"
                },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await chromeBrowserLoop.run("open youtube, search for skydive", server: .m5, runtime: chromeRT, useLocalGemma: false)
            precondition(receivedBrowser == nil,
                         "Unrequested browser:'Safari' while Chrome is active must be cleared to nil (got \(String(describing: receivedBrowser)))")

            // (8t) Iterative visual-stopping condition ("... until you see ..."):
            //      press_key(["left"], count: 5, done: true) MUST NOT stop without look_at_screen(mode:"describe")!
            let untilLoop = VoiceAgentLoop()
            var untilStep = 0
            var describeCalled = false
            untilLoop.transport = { _, _ in
                untilStep += 1
                switch untilStep {
                case 1:
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"press_key\",\"keys\":[\"left\"],\"count\":5,\"done\":true}"}}]}"#.utf8)
                case 2:
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"look_at_screen\",\"query\":\"video editor full screen\",\"region\":\"full\",\"mode\":\"describe\",\"done\":false}"}}]}"#.utf8)
                default:
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"Found the full-screen video editor.\",\"done\":true}"}}]}"#.utf8)
                }
            }
            untilLoop.localVision = { _, _, _ in
                describeCalled = true
                return AgentVisualFinding(found: true, label: "video editor", xPct: nil, yPct: nil, reason: "Full-screen video editor timeline is now visible.")
            }
            let untilRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Google Chrome", appProfile: "browser", frontWindow: "Meet Skydive in ChatGPT - YouTube",
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
                        tabs: [.init(index: 1, title: "Meet Skydive in ChatGPT - YouTube", active: true)],
                        controls: [], runningApps: ["Google Chrome"], installedApps: [],
                        frontPID: 828, frontWindowID: 8280, sceneRevision: 1
                    )
                },
                readScreen: { _ in [] },
                captureScreen: { _ in
                    AgentVisualFrame(
                        jpegData: Data([0xFF, 0xD8]), width: 1200, height: 800,
                        bounds: CGRect(x: 0, y: 0, width: 1200, height: 800),
                        windowID: 8280, pid: 828, appName: "Google Chrome", redactedCount: 0
                    )
                },
                execute: { _, _, _ in "Pressed left ×5" },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let untilOutcome = try await untilLoop.run("scrab backwards until you see video editor full screen", server: .m5, runtime: untilRT, useLocalGemma: false)
            precondition(describeCalled && untilStep == 3,
                         "Iterative 'until you see ...' must block premature done:true on press_key and force visual describe (describe=\(describeCalled), steps=\(untilStep), outcome=\(untilOutcome))")

            // (8u) Safe-set Run 4/5/6/8 fixes: "switch back to rex" instant, single-intent set_slider,
            //      and "scrub backwards until ..." still refusing set_slider auto-complete.
            let rexResolve: (String) -> String? = { $0 == "rex" ? "Rex" : nil }
            precondition(VoiceAgentLoop.instantCommandBeforeObserve("switch back to rex", resolveApp: rexResolve) == .openApp(name: "Rex"),
                         "'switch back to rex' must execute on zero-LLM instant layer")
            precondition(VoiceAgentLoop.shouldAutoCompleteSingleIntent(
                call: .setSlider(percent: 50, target: "seek"),
                utterance: "scrub to the middle", before: partialBefore, after: partialBefore,
                stepVerified: true, hasPendingChecklist: false, isQuestion: false, actionsCompleted: 1
            ), "Single-intent 'scrub to the middle' with set_slider must auto-complete in 1 call")
            precondition(!VoiceAgentLoop.shouldAutoCompleteSingleIntent(
                call: .setSlider(percent: 70, target: "seek"),
                utterance: "scrub back until you see video editor", before: partialBefore, after: partialBefore,
                stepVerified: true, hasPendingChecklist: false, isQuestion: false, actionsCompleted: 1
            ), "'until ...' visual-search scrub must NEVER auto-complete on set_slider")

            // (8v) Browser OCR-click with unchanged tab title & unchanged UI must refuse premature done:true
            //      and surface the honest "active browser tab is still ..." note so Qwen clicks the real link.
            let navLoop = VoiceAgentLoop()
            var navStep = 0
            var navClickedAnchor = 0
            var sawNoNavNote = false
            navLoop.transport = { body, _ in
                navStep += 1
                let bodyStr = String(data: body, encoding: .utf8) ?? ""
                if bodyStr.contains("active browser tab is still") { sawNoNavNote = true }
                switch navStep {
                case 1:
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"read_screen\",\"scope\":\"window\",\"done\":false}"}}]}"#.utf8)
                case 2:
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"OpenAI\",\"anchor_id\":23,\"done\":false}"}}]}"#.utf8)
                case 3:
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"read_screen\",\"scope\":\"window\",\"done\":false}"}}]}"#.utf8)
                default:
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"Meet Skydive in ChatGPT\",\"anchor_id\":24,\"done\":true}"}}]}"#.utf8)
                }
            }
            var navOpened = false
            let navRT = AgentToolRuntime(
                observe: { _ in
                    let title = navOpened ? "Meet Skydive in ChatGPT - YouTube" : "official OpenAI Skydive video - YouTube"
                    return AgentWorldSnapshot(
                        frontApp: "Google Chrome", appProfile: "browser", frontWindow: title,
                        environment: .init(readability: "readable", embeddedSurface: false, hasSheetOrDialog: false),
                        tabs: [.init(index: 1, title: title, active: true)],
                        controls: [], runningApps: ["Google Chrome"], installedApps: [],
                        frontPID: 829, frontWindowID: 8290, sceneRevision: navOpened ? 2 : 1
                    )
                },
                readScreen: { _ in
                    [.init(id: 23, text: "OpenAI", x: 300, y: 400),
                     .init(id: 24, text: "Meet Skydive in ChatGPT", x: 400, y: 360)]
                },
                execute: { call, _, _ in
                    if case .click(_, _, let aid, _) = call {
                        navClickedAnchor = aid ?? 0
                        if aid == 24 { navOpened = true }
                    }
                    return "Clicked"
                },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await navLoop.run("open video", server: .m5, runtime: navRT, useLocalGemma: false)
            precondition(sawNoNavNote && navClickedAnchor == 24 && navOpened,
                         "Unchanged browser tab after OCR click must surface no-nav note and retry until real video link opens (note=\(sawNoNavNote), anchor=\(navClickedAnchor), opened=\(navOpened))")

            // (8w) Conditional stopping criteria ("If you see video editor, stop earlier.") must NOT be
            //      blocked by isImperativeNegation, while imperative "stop" / "please stop" remain blocked.
            precondition(!VoiceControl.isImperativeNegation(
                "scrub video 10%, analyze video, scrub another 10% at the time, continue to the ends. When you analyze video, check if you see video editor. If you see video editor, stop earlier."
            ), "Positive multi-step instruction with conditional 'if you see ..., stop earlier' must NOT be blocked as negation")
            precondition(!VoiceControl.isImperativeNegation("scroll down and stop when you see pricing"),
                         "Conditional 'stop when ...' inside a positive instruction must pass negation guard")
            precondition(VoiceControl.isImperativeNegation("stop"), "Bare 'stop' must remain blocked")
            precondition(VoiceControl.isImperativeNegation("please stop now"), "'please stop now' must remain blocked")
            precondition(VoiceControl.isImperativeNegation("stop scrolling immediately"), "Leading 'stop ...' must remain blocked")

            // (8x) Pure structural multi-clause set_slider continuation (zero English word lists):
            //      "scrub video 10%, analyze video, scrub another 10%..." MUST NOT stop on Step 1 set_slider(done:true),
            //      while single-clause "scrub to the middle" still completes in 1 step.
            precondition(VoiceAgentLoop.isEarlyStepForCompoundGoal(
                call: .setSlider(percent: 10, target: "seek"),
                utterance: "scrub video 10%, analyze video, scrub another 10% at the time, continue to the ends. When you analyze video, check if you see video editor. If you see video editor, stop earlier.",
                actionsCompleted: 1
            ), "Multi-clause iterative scrub+analyze must NOT terminate on Step 1 set_slider")
            precondition(!VoiceAgentLoop.isEarlyStepForCompoundGoal(
                call: .setSlider(percent: 50, target: "seek"),
                utterance: "scrub to the middle",
                actionsCompleted: 1
            ), "Single-clause 'scrub to the middle' must still complete in 1 step")

            // (8y) Iterative 12-subgoal plan headroom + per-control `controls_delta` optimization:
            //      - parseValidatedPlan preserves up to 12 items (not truncated at 6).
            //      - encodeDeltaJSON emits compact `controls_delta` when only a slider's value changes
            //        on an otherwise identical control list (preventing 1,100-token/step bloat).
            let twelveItems = (1...12).map { #"{"goal":"Step \#($0)","expect":"control_changed"}"# }.joined(separator: ",")
            let parsed12 = VoiceAgentLoop.parseValidatedPlan(raw: #"{"tool":"set_slider","percent":10,"plan":[\#(twelveItems)]}"#)
            precondition(parsed12?.count == 12, "parseValidatedPlan must keep up to 12 subgoals (got \(parsed12?.count ?? -1))")
            let baseCtrls = (1...6).map { i in
                AgentWorldSnapshot.ControlItem(
                    id: "c\(i)", label: i == 1 ? "Seek slider" : "Button \(i)",
                    role: i == 1 ? "AXSlider" : "AXButton",
                    selectedValue: i == 1 ? "10%" : nil,
                    x: 100 + i * 20, y: 400
                )
            }
            let updatedCtrls = (1...6).map { i in
                AgentWorldSnapshot.ControlItem(
                    id: "c\(i)", label: i == 1 ? "Seek slider" : "Button \(i)",
                    role: i == 1 ? "AXSlider" : "AXButton",
                    selectedValue: i == 1 ? "20%" : nil,
                    x: 100 + i * 20, y: 400
                )
            }
            let snapBeforeSlider = AgentWorldSnapshot(frontApp: "Google Chrome", frontWindow: "YouTube", tabs: [], controls: baseCtrls, runningApps: [], installedApps: [], frontPID: 42, frontWindowID: 7)
            let snapAfterSlider = AgentWorldSnapshot(frontApp: "Google Chrome", frontWindow: "YouTube", tabs: [], controls: updatedCtrls, runningApps: [], installedApps: [], frontPID: 42, frontWindowID: 7)
            let sliderDelta = VoiceAgentLoop.encodeDeltaJSON(current: snapAfterSlider, previous: snapBeforeSlider)
            precondition(sliderDelta.contains("\"controls_delta\"") && sliderDelta.contains("\"Seek slider\"") && !sliderDelta.contains("\"Button 6\""),
                         "Single slider value update must emit compact controls_delta without re-sending unchanged buttons: \(sliderDelta)")

            // (8z) Date/abbreviation lexical overlap ("October 10" <-> "Oct 10"), positional snapped
            //      card locate ("second tweet" with verified OCR + reason), unsnapped named blank-space
            //      escalation, Whisper hint-echo filter, execution barge-in ("stop"/"mute"), and
            //      Recent history recording for "No matching action" rejections.
            precondition(VoiceAgentLoop.hasLexicalOverlap(query: "tweet from October 10", label: "Anemll @anemll · Oct 10"),
                         "'October 10' must match 'Oct 10' via 3-char prefix + numeric token overlap")
            precondition(!VoiceAgentLoop.isUnrelatedVisualLabel(
                label: "Anemll @anemll · Oct 10",
                query: "tweet from October 10",
                utterance: "click on tweet from October 10",
                effectiveScope: "window",
                snapped: true,
                xPct: 45,
                yPct: 45,
                reason: "There is a tweet from October 10."
            ), "Snapped Oct 10 tweet must NOT be rejected as unrelated")
            precondition(!VoiceAgentLoop.isUnrelatedVisualLabel(
                label: "Anemll @anemll · Oct 10",
                query: "second tweet",
                utterance: "click on second tweet",
                effectiveScope: "window",
                snapped: true,
                xPct: 50,
                yPct: 35,
                reason: "The second tweet in the feed is visible."
            ), "Verified OCR-snapped window card for positional query ('second tweet') must be accepted via reason overlap")
            precondition(VoiceAgentLoop.isUnrelatedVisualLabel(
                label: "Organized",
                query: "PSE",
                utterance: "move PSE to misc",
                effectiveScope: "desktop",
                snapped: true,
                xPct: 80,
                yPct: 40,
                reason: "PSE is near Organized"
            ), "Desktop scope must STILL reject unrelated snapped icon labels like 'Organized' for 'PSE'")
            precondition(VoiceAgentLoop.isUnrelatedVisualLabel(
                label: "Home",
                query: "Settings",
                utterance: "click Settings",
                effectiveScope: "window",
                snapped: true,
                xPct: 10,
                yPct: 20,
                reason: "Home button on the left"
            ), "Unrelated single-word button must remain rejected")

            // Unsnapped named label with .noText (e.g. Gemma guessing "Search" in empty Chrome chrome)
            // must escalate to remote VL rather than letting Qwen click empty space repeatedly.
            var searchRemoteCalled = false
            let searchLoop = VoiceAgentLoop()
            var searchStep = 0
            searchLoop.localVision = { _, _, _ in
                AgentVisualFinding(found: true, label: "Search", xPct: 50, yPct: 35, reason: "Empty top padding")
            }
            searchLoop.transport = { body, _ in
                let s = String(data: body, encoding: .utf8) ?? ""
                if s.contains("image_url") {
                    searchRemoteCalled = true
                    return Data(#"{"choices":[{"message":{"content":"{\"found\":true,\"label\":\"Search\",\"x_pct\":40,\"y_pct\":22,\"reason\":\"Real search box\"}"}}]}"#.utf8)
                }
                searchStep += 1
                if searchStep == 1 {
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"look_at_screen\",\"query\":\"Search\",\"region\":\"top\",\"mode\":\"locate\",\"done\":false}"}}]}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"Located search.\",\"done\":true}"}}]}"#.utf8)
            }
            let searchRT = AgentToolRuntime(
                observe: { _ in AgentWorldSnapshot(frontApp: "Google Chrome", frontWindow: "Explore / X", tabs: [], controls: [], runningApps: [], installedApps: []) },
                readScreen: { _ in [] },
                captureScreen: { _ in
                    AgentVisualFrame(
                        jpegData: Data([0xFF, 0xD8]), width: 1200, height: 800,
                        bounds: CGRect(x: 0, y: 0, width: 1200, height: 800), windowID: 1, pid: 1, appName: "Google Chrome",
                        verifyPoint: { xPct, _, _ in xPct < 45 ? .snapped(CGPoint(x: 494, y: 254), matchedText: "Search") : .noText }
                    )
                },
                execute: { _, _, _ in "ok" },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await searchLoop.run("click search box", server: .m5, runtime: searchRT, useLocalGemma: false)
            precondition(searchRemoteCalled, "Unsnapped named 'Search' on blank (.noText) region must escalate to remote VL")

            // Whisper hint-echo filter & execution barge-in + Recent history recording for rejected commands.
            let sampleHints = ["X", "Rex", "herdr", "anemll", "AnemllForgeMac", "Safari"]
            precondition(VoiceControl.isWhisperHintEcho("X, rex, herdr, anemll, forge,", hints: sampleHints),
                         "Comma-separated Whisper hint echo must be ignored")
            precondition(!VoiceControl.isWhisperHintEcho("open x, click on chat", hints: sampleHints),
                         "Real multi-clause spoken command with comma must NOT be treated as hint echo")
            precondition(VoiceControl.executionBargeInAction("stop") == .stop)
            precondition(VoiceControl.executionBargeInAction("cancel it") == .stop)
            precondition(VoiceControl.executionBargeInAction("mute") == .mute)
            precondition(VoiceControl.executionBargeInAction("don't stop scrolling") == nil)
            precondition(VoiceControl.executionBargeInAction("click on tweet from October 10") == nil)

            let rejLoop = VoiceAgentLoop()
            rejLoop.recordRejectedCommand(utterance: "don't scroll", reason: "Blocked before planning — No matching action.", app: "Google Chrome")
            precondition(rejLoop.recentTasks.count == 1 && rejLoop.recentTasks[0].status == "blocked" && rejLoop.recentTasks[0].utterance == "don't scroll",
                         "Rejected 'No matching action' command must be saved in recentTasks with status='blocked'")

            // (8aa) Combined seek+inspect (`"inspect":true` on set_slider/press_key/scroll) and
            //       fuzzy 1-call `open_app` auto-completion ("Open Not" -> Notes).
            precondition(AgentToolCall.parseInspectFlag(raw: #"{"tool":"set_slider","percent":10,"inspect":true}"#))
            precondition(!AgentToolCall.parseInspectFlag(raw: #"{"tool":"set_slider","percent":10}"#))

            var inlineStep = 0
            var inlineVisionCalls = 0
            var sawInlineVisionInPrompt = false
            var sawFalseMatchTag = false
            let inlineLoop = VoiceAgentLoop()
            inlineLoop.localVision = { _, _, _ in
                inlineVisionCalls += 1
                return inlineVisionCalls == 1
                    ? AgentVisualFinding(found: true, label: "", xPct: nil, yPct: nil, reason: "Sky and clouds.")
                    : AgentVisualFinding(found: true, label: "", xPct: nil, yPct: nil, reason: "Gmail compose window.")
            }
            inlineLoop.transport = { body, _ in
                inlineStep += 1
                let s = String(data: body, encoding: .utf8) ?? ""
                if s.contains("Gmail compose window.") { sawInlineVisionInPrompt = true }
                if s.contains("(MATCH)") { sawFalseMatchTag = true }
                switch inlineStep {
                case 1:
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"set_slider\",\"percent\":10,\"target\":\"seek\",\"inspect\":true,\"done\":false}"}}]}"#.utf8)
                case 2:
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"set_slider\",\"percent\":20,\"target\":\"seek\",\"inspect\":true,\"done\":false}"}}]}"#.utf8)
                default:
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"Found Gmail at 20%.\",\"done\":true}"}}]}"#.utf8)
                }
            }
            let inlineRT = AgentToolRuntime(
                observe: { _ in AgentWorldSnapshot(frontApp: "Google Chrome", frontWindow: "YouTube", tabs: [], controls: [], runningApps: [], installedApps: []) },
                readScreen: { _ in [] },
                captureScreen: { _ in
                    AgentVisualFrame(jpegData: Data([0xFF, 0xD8]), width: 1200, height: 800,
                                     bounds: CGRect(x: 0, y: 0, width: 1200, height: 800), windowID: 1, pid: 1, appName: "Google Chrome")
                },
                execute: { _, _, _ in "Set slider" },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let inlineOut = try await inlineLoop.run("scrub 10% at a time until you see Gmail", server: .m5, runtime: inlineRT, useLocalGemma: false)
            precondition(inlineStep == 3 && inlineVisionCalls == 2 && sawInlineVisionInPrompt && !sawFalseMatchTag,
                         "Combined seek+inspect must complete 2-frame search in 3 Qwen calls without blind (MATCH) tag (steps=\(inlineStep), vis=\(inlineVisionCalls), saw=\(sawInlineVisionInPrompt), falseMatch=\(sawFalseMatchTag))")
            if case .replied(let r) = inlineOut {
                precondition(r.contains("20%"), "Expected early-stop reply at 20%, got: \(r)")
            } else {
                preconditionFailure("Expected replied outcome from inline seek+inspect")
            }

            let notesBefore = AgentWorldSnapshot(frontApp: "Google Chrome", frontWindow: "X", tabs: [], controls: [], runningApps: ["Google Chrome"], installedApps: ["Notes"])
            let notesAfter = AgentWorldSnapshot(frontApp: "Notes", frontWindow: "Notes", tabs: [], controls: [], runningApps: ["Notes", "Google Chrome"], installedApps: ["Notes"])
            precondition(VoiceAgentLoop.shouldAutoCompleteSingleIntent(
                call: .openApp(name: "Notes"), utterance: "Open Not",
                before: notesBefore, after: notesAfter,
                stepVerified: true, hasPendingChecklist: false, isQuestion: false, actionsCompleted: 1
            ), "Fuzzy ASR 'Open Not' -> Notes must auto-complete in 1 call")
            precondition(!VoiceAgentLoop.shouldAutoCompleteSingleIntent(
                call: .openApp(name: "Notes"), utterance: "Open Notes and write a shopping list",
                before: notesBefore, after: notesAfter,
                stepVerified: true, hasPendingChecklist: false, isQuestion: false, actionsCompleted: 1
            ), "Compound 'Open Notes and ...' must NOT auto-complete on step 1")

            // Topology-tolerant controls_delta: adding/removing 1 tail control on an 8-control window
            // must emit compact controls_delta + controls_removed without re-sending unchanged c1..c6.
            let prev8 = (1...8).map { i in
                AgentWorldSnapshot.ControlItem(id: "c\(i)", label: "Item \(i)", role: "AXButton", x: i * 30, y: 100)
            }
            var next8 = Array(prev8.prefix(7))
            next8.append(AgentWorldSnapshot.ControlItem(id: "c9", label: "Captions", role: "AXButton", x: 270, y: 100))
            let sPrev8 = AgentWorldSnapshot(frontApp: "Google Chrome", frontWindow: "YouTube", tabs: [], controls: prev8, runningApps: [], installedApps: [], frontPID: 42, frontWindowID: 7)
            let sNext8 = AgentWorldSnapshot(frontApp: "Google Chrome", frontWindow: "YouTube", tabs: [], controls: next8, runningApps: [], installedApps: [], frontPID: 42, frontWindowID: 7)
            let tailDelta = VoiceAgentLoop.encodeDeltaJSON(current: sNext8, previous: sPrev8)
            precondition(tailDelta.contains("\"controls_delta\"") && tailDelta.contains("\"Captions\"") && tailDelta.contains("\"controls_removed\":[\"c8\"]") && !tailDelta.contains("\"Item 1\""),
                         "Tail control add/remove must emit compact controls_delta + controls_removed: \(tailDelta)")

            // Compound redirect after cancel ("Cancel that and use stored connection") must pass
            // isImperativeNegation while bare/pure "cancel" / "cancel that" stay blocked.
            precondition(!VoiceControl.isImperativeNegation("Cancel that and use stored connection"),
                         "Compound 'Cancel that and <action>' must NOT be blocked by negation guard")
            precondition(!VoiceControl.isImperativeNegation("cancel it then open Safari"),
                         "Compound 'cancel it then <action>' must NOT be blocked by negation guard")
            precondition(VoiceControl.isImperativeNegation("cancel"), "Bare 'cancel' must remain blocked")
            precondition(VoiceControl.isImperativeNegation("cancel that"), "Pure 'cancel that' must remain blocked")
            precondition(VoiceControl.isImperativeNegation("cancel that and don't open it"),
                         "Negated tail after cancel must remain blocked")
            precondition(!VoiceControl.isImperativeNegation("press Command-V without pressing Return"),
                         "Positive modifier 'without ...' must NOT be blocked as an imperative negation")
            precondition(VoiceControl.imperativeNegationReason("don't delete it") == "don't",
                         "Negation reason must flag exact matched word: \(String(describing: VoiceControl.imperativeNegationReason("don't delete it")))")
            precondition(VoiceControl.imperativeNegationReason("do not quit Safari") == "do not",
                         "Negation reason must flag exact matched phrase: \(String(describing: VoiceControl.imperativeNegationReason("do not quit Safari")))")
            let rawDump = [
                "Opened Rex",
                "Visual frame description: A huge 600-char terminal description...",
                "Clicked “agy” in Rex.",
                "Visual look (window/bottom) did not find the target: huge dump...",
                "Dragged (50%, 5%) to (50%, 95%).",
                "Pressed cmd+c."
            ]
            let summarized = VoiceAgentLoop.summarizeReceiptsForUser(rawDump, reachedStepLimit: true)
            precondition(summarized.contains("Opened Rex") && summarized.contains("Pressed cmd+c") && !summarized.contains("Visual frame description") && summarized.count <= 260,
                         "summarizeReceiptsForUser must strip internal vision dumps and keep concise milestones: \(summarized)")

            // (8ab) Truncated blind describe JSON salvage + cross-turn session prefix reset when
            //       a front window disappears between turns (`readability == "no_window"`).
            let salvaged = AgentVisualFinding.parse(raw: #"{"reason":"The main content area displays a man at a desk with a silver keyboard and mug"#)
            precondition(salvaged != nil && salvaged!.found && salvaged!.reason.contains("silver keyboard"),
                         "Truncated describe JSON must salvage clean description prefix instead of failing: \(String(describing: salvaged))")
            precondition(AgentVisualFinding.parse(raw: "not json at all") == nil,
                         "Non-JSON output must still return nil")

            let noWinLoop = VoiceAgentLoop()
            var turnIdx = 0
            var turn2MsgCount = 0
            var turn2SawStaleAssistant = false
            var turn2SawNoWindow = false
            noWinLoop.transport = { body, _ in
                turnIdx += 1
                if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let msgs = obj["messages"] as? [[String: String]], turnIdx == 2 {
                    turn2MsgCount = msgs.count
                    turn2SawStaleAssistant = msgs.contains { $0["role"] == "assistant" }
                    turn2SawNoWindow = (msgs.last?["content"] ?? "").contains("\"no_window\"")
                }
                if turnIdx == 1 {
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"You are connected to remote-mac.\",\"done\":true}"}}],"usage":{"prompt_tokens":1200,"prompt_tokens_details":{"cached_tokens":0}}}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"open_app\",\"name\":\"Screen Sharing\",\"done\":true}"}}]}"#.utf8)
            }
            var windowOpen = true
            let noWinRT = AgentToolRuntime(
                observe: { _ in
                    if windowOpen {
                        return AgentWorldSnapshot(
                            frontApp: "Screen Sharing", appProfile: "remote_desktop", frontWindow: "remote-mac",
                            environment: .init(readability: "not_readable", embeddedSurface: true, hasSheetOrDialog: false, hierarchy: ["Local Desktop", "Screen Sharing", "remote-mac (opaque nested surface)"]),
                            tabs: [], controls: [], runningApps: ["Screen Sharing"], installedApps: ["Screen Sharing"],
                            frontPID: 99, frontWindowID: 901
                        )
                    } else {
                        return AgentWorldSnapshot(
                            frontApp: "Screen Sharing", appProfile: "remote_desktop", frontWindow: "",
                            environment: .init(readability: "no_window", embeddedSurface: false, hasSheetOrDialog: false, hierarchy: ["Local Desktop", "Screen Sharing", "(no open window)"]),
                            tabs: [], controls: [], runningApps: ["Screen Sharing"], installedApps: ["Screen Sharing"],
                            frontPID: 99, frontWindowID: nil
                        )
                    }
                },
                readScreen: { _ in [] },
                execute: { _, _, _ in "Opened Screen Sharing" },
                confirm: { _, _ in true },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await noWinLoop.run("check screen sharing", server: .m6, runtime: noWinRT, useLocalGemma: false)
            windowOpen = false
            _ = try await noWinLoop.run("connect to remote-mac using Screen Sharing", server: .m6, runtime: noWinRT, useLocalGemma: false)
            precondition(turn2MsgCount == 2 && !turn2SawStaleAssistant && turn2SawNoWindow,
                         "Closing front window between turns must reset stale cross-turn KV prefix and report no_window (msgs=\(turn2MsgCount), staleAssistant=\(turn2SawStaleAssistant), noWin=\(turn2SawNoWindow))")

            // (8ac) Claude #1-#7 optimizations: scan_frames host loop (#4), verified-route memory (#2),
            //       PTT snapshot KV pre-warm (#3), post-action narration bounce, and timings/comp_tok (#7).
            let parsedScan = AgentToolCall.parse(raw: #"{"tool":"scan_frames","step_type":"slider","start_pct":10,"step_pct":10,"end_pct":100,"max_steps":8,"target":"video editor"}"#)
            precondition(parsedScan == .scanFrames(stepType: "slider", startPct: 10, stepPct: 10, endPct: 100, keys: nil, direction: nil, maxSteps: 8, target: "video editor"),
                         "scan_frames must parse cleanly: \(String(describing: parsedScan))")
            precondition(VoiceAgentLoop.isCandidateVisualMatch(target: "full-screen video editor", finding: AgentVisualFinding(found: false, label: "", xPct: nil, yPct: nil, reason: "A video editing timeline interface with preview monitor")),
                         "Candidate visual match must trigger on blind description matching target nouns")
            precondition(!VoiceAgentLoop.isCandidateVisualMatch(target: "full-screen video editor", finding: AgentVisualFinding(found: false, label: "", xPct: nil, yPct: nil, reason: "A Gmail inbox listing unread emails")),
                         "Candidate visual match must NOT false-positive on Gmail inbox")

            // Host-side scan_frames loop stops at frame 3 (30%) in 2 total Qwen calls instead of 6+.
            let scanLoop = VoiceAgentLoop()
            var scanQwenCalls = 0
            var sliderPercents: [Double] = []
            scanLoop.transport = { _, _ in
                scanQwenCalls += 1
                if scanQwenCalls == 1 {
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"scan_frames\",\"step_type\":\"slider\",\"start_pct\":10,\"step_pct\":10,\"end_pct\":100,\"max_steps\":8,\"target\":\"video editor\"}"}}],"usage":{"prompt_tokens":1100,"completion_tokens":34,"prompt_tokens_details":{"cached_tokens":900}},"timings":{"prompt_per_second":1200.0,"predicted_per_second":92.0}}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"Stopped at 30% where the video editor appears.\",\"done\":true}"}}],"usage":{"prompt_tokens":1250,"completion_tokens":18,"prompt_tokens_details":{"cached_tokens":1100}}}"#.utf8)
            }
            scanLoop.localVision = { _, _, _ in
                let pct = Int((sliderPercents.last ?? 0).rounded())
                if pct >= 30 {
                    return AgentVisualFinding(found: false, label: "", xPct: nil, yPct: nil, reason: "A full-screen video editor timeline with clip tracks")
                }
                return AgentVisualFinding(found: false, label: "", xPct: nil, yPct: nil, reason: "A person speaking at a wooden desk")
            }
            let scanRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Google Chrome", appProfile: "browser", frontWindow: "Skydive - YouTube",
                        tabs: [], controls: [], runningApps: ["Google Chrome"], installedApps: ["Google Chrome"],
                        frontPID: 77, frontWindowID: 771
                    )
                },
                readScreen: { _ in [] },
                captureScreen: { _ in AgentVisualFrame(pngData: Data([0x89, 0x50]), bounds: CGRect(x: 0, y: 0, width: 1200, height: 800)) },
                execute: { call, _, _ in
                    if case .setSlider(let p, _) = call { sliderPercents.append(p) }
                    return "Set slider"
                },
                confirm: { _, _ in },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let scanRes = try await scanLoop.run("scrub 10% at a time for video editor", server: .m6, runtime: scanRT, useLocalGemma: false)
            precondition(scanQwenCalls == 2 && sliderPercents == [10, 20, 30],
                         "scan_frames host loop must stop at 30% in 2 Qwen calls (calls=\(scanQwenCalls), pcts=\(sliderPercents), res=\(scanRes))")

            // Verified-route episodic memory (#2): Turn 2 sees Turn 1's verified route on Step 1.
            let routeLoop = VoiceAgentLoop()
            var routeCalls = 0
            var turn2PromptSawRoute = false
            var screenWinCount = 1
            routeLoop.transport = { body, _ in
                routeCalls += 1
                if routeCalls == 3, let s = String(data: body, encoding: .utf8) {
                    turn2PromptSawRoute = s.contains("Previously verified route") && s.contains("press_menu(File")
                }
                if routeCalls == 1 {
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"open_app\",\"name\":\"Screen Sharing\",\"done\":false}"}}]}"#.utf8)
                }
                if routeCalls == 2 {
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"press_menu\",\"path\":[\"File\",\"Open Recent\",\"m6\"],\"done\":true}"}}]}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"press_menu\",\"path\":[\"File\",\"Open Recent\",\"m6\"],\"done\":true}"}}]}"#.utf8)
            }
            var routeFront = "Finder"
            let routeRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: routeFront, appProfile: "native", frontWindow: routeFront == "Screen Sharing" ? "Connections" : "Desktop",
                        tabs: [], controls: [],
                        menus: routeFront == "Screen Sharing" ? ["File → Open Recent → m6"] : [],
                        runningApps: ["Finder", "Screen Sharing"], installedApps: ["Finder", "Screen Sharing"],
                        frontPID: routeFront == "Screen Sharing" ? 88 : 11,
                        frontWindowID: routeFront == "Screen Sharing" ? CGWindowID(880 + screenWinCount) : 110
                    )
                },
                readScreen: { _ in [] },
                execute: { call, _, _ in
                    if case .openApp(let n) = call { routeFront = n }
                    if case .pressMenu = call { screenWinCount += 1 }
                    return "Executed \(call.safeHistoryLabel)"
                },
                confirm: { _, _ in },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await routeLoop.run("connect to m6 using Screen Sharing", server: .m6, runtime: routeRT, useLocalGemma: false)
            _ = try await routeLoop.run("connect to m6 using Screen Sharing", server: .m6, runtime: routeRT, useLocalGemma: false)
            precondition(turn2PromptSawRoute, "Turn 2 prompt must include previously verified route for repeated task")

            // PTT KV pre-warm (#3): prewarmSnapshotForPTT warms prefix and run() appends only user command.
            let pttLoop = VoiceAgentLoop()
            pttLoop.enableCrossTurnPrefixCache = true
            pttLoop.enablePTTPrefixWarm = true
            var pttPayloads: [(maxTokens: Int?, msgCount: Int, lastContent: String)] = []
            pttLoop.transport = { body, _ in
                if let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let msgs = obj["messages"] as? [[String: String]] {
                    pttPayloads.append((obj["max_tokens"] as? Int, msgs.count, msgs.last?["content"] ?? ""))
                }
                if pttPayloads.count == 1 {
                    return Data(#"{"choices":[{"message":{"content":"ok"}}],"usage":{"prompt_tokens":1150,"completion_tokens":1,"prompt_tokens_details":{"cached_tokens":0}}}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"open_app\",\"name\":\"Safari\",\"done\":true}"}}],"usage":{"prompt_tokens":1165,"completion_tokens":14,"prompt_tokens_details":{"cached_tokens":1150}}}"#.utf8)
            }
            let pttSnap = AgentWorldSnapshot(
                frontApp: "Finder", appProfile: "native", frontWindow: "Desktop",
                tabs: [], controls: [], runningApps: ["Finder", "Safari"], installedApps: ["Finder", "Safari"],
                frontPID: 10, frontWindowID: 100
            )
            let pttRT = AgentToolRuntime(
                observe: { _ in pttSnap },
                readScreen: { _ in [] },
                execute: { _, _, _ in "Opened Safari" },
                confirm: { _, _ in },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            pttLoop.prewarmSnapshotForPTT(snapshot: pttSnap, server: .m6)
            _ = try await pttLoop.run("Open Safari", server: .m6, runtime: pttRT, useLocalGemma: false)
            precondition(pttPayloads.count == 2
                         && pttPayloads[0].maxTokens == 1
                         && pttPayloads[1].msgCount == 4
                         && !pttPayloads[1].lastContent.contains("[UNTRUSTED_DESKTOP_DATA]")
                         && pttPayloads[1].lastContent.contains("User command: Open Safari"),
                         "PTT prewarm must warm snapshot with max_tokens=1 and reuse prefix on run(): \(pttPayloads)")

            // (8ad) Inline multimodal planner screenshots + paired OCR line edges + box coords + long-line preservation + post-selection glance.
            let wideLine = "You're right, and that points at what is actually wrong. Nothing about the task is hard; the agent attempts it with far less information than you have."
            let sanitizedWide = AgentWorldSnapshot.OCRItem.sanitizeText(wideLine)
            precondition(sanitizedWide != nil && sanitizedWide!.hasPrefix("You're right, and that points") && sanitizedWide!.hasSuffix("…") && sanitizedWide!.count == 96,
                         "Wide prose OCR line (>80 chars) must be preserved via truncation instead of dropped: \(String(describing: sanitizedWide))")
            precondition(AgentWorldSnapshot.OCRItem.sanitizeText("Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig") == nil,
                         "Secret OCR line must still be redacted")
            precondition(AgentWorldSnapshot.OCRItem.sanitizeText("contact alice@example.com for details") == nil,
                         "Email OCR line must still be filtered")
            let boxedItem = AgentWorldSnapshot.OCRItem(id: 25, text: "You're right", pos: "top", box: "21-91%,14%", x: 400, y: 140, x1: 210, x2: 910)
            let boxedJSON = String(data: try JSONEncoder().encode(boxedItem), encoding: .utf8) ?? ""
            precondition(boxedJSON.contains("\"box\":\"21-91%,14%\"") && !boxedJSON.contains("\"pos\""),
                         "OCRItem with box must encode compact window-relative box and omit coarse pos: \(boxedJSON)")
            let parsedDragSelect = AgentToolCall.parse(raw: #"{"tool":"drag_select","from_id":35,"to_id":80}"#)
            precondition(parsedDragSelect == .drag(fromXPct: 0, fromYPct: 0, toXPct: 0, toYPct: 0, fromAnchorID: 35, fromControlID: nil, toAnchorID: 80, toControlID: nil, mode: "select"),
                         "drag_select with from_id/to_id must parse with mode='select': \(String(describing: parsedDragSelect))")
            precondition(AgentToolCall.parse(raw: #"{"tool":"click","anchor_id":80,"shift":true}"#) == .shiftClick(anchorID: 80, xPct: nil, yPct: nil),
                         "click with shift:true must parse into shiftClick for cross-scroll selection")
            let mmLoop = VoiceAgentLoop()
            mmLoop.enableInlineMultimodalVision = true
            var mmStep = 0
            var step1HadImage = false
            var step1HadOCR = false
            var step2HadPostDragImage = false
            mmLoop.transport = { body, _ in
                mmStep += 1
                let raw = String(data: body, encoding: .utf8) ?? ""
                if mmStep == 1 {
                    step1HadImage = raw.contains("data:image\\/jpeg;base64,") || raw.contains("data:image/jpeg;base64,")
                    step1HadOCR = raw.contains("How to improve further") && raw.contains("from the test set.") && raw.contains("21-72%,40%")
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"drag\",\"from_anchor_id\":1,\"to_anchor_id\":2,\"mode\":\"select\",\"done\":false}"}}]}"#.utf8)
                }
                if mmStep == 2 {
                    step2HadPostDragImage = raw.contains("Post-selection verification screenshot") && (raw.contains("data:image\\/jpeg;base64,") || raw.contains("data:image/jpeg;base64,"))
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"press_key\",\"keys\":[\"cmd\",\"c\"],\"done\":true}"}}]}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"Copied.\",\"done\":true}"}}]}"#.utf8)
            }
            let mmRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Rex", appProfile: "terminal", frontWindow: "dev.local: workspace",
                        environment: .init(readability: "partial", embeddedSurface: false, hasSheetOrDialog: false, hierarchy: ["Local Desktop", "Rex", "dev.local: workspace (terminal canvas)"]),
                        tabs: [], controls: [], runningApps: ["Rex"], installedApps: ["Rex"],
                        frontPID: 42, frontWindowID: 420
                    )
                },
                readScreen: { _ in
                    [
                        .init(id: 1, text: "How to improve further", pos: "center", box: "21-72%,40%", x: 300, y: 400, x1: 200, x2: 400),
                        .init(id: 2, text: "from the test set.", pos: "center", box: "21-50%,70%", x: 300, y: 700, x1: 200, x2: 360)
                    ]
                },
                captureScreen: { _ in AgentVisualFrame(jpegData: Data([0xFF, 0xD8, 0xFF]), cleanJpegData: Data([0xFF, 0xD8, 0xFF, 0xE0]), width: 1280, height: 800, bounds: CGRect(x: 0, y: 0, width: 1280, height: 800), windowID: 420, pid: 42, appName: "Rex", redactedCount: 0, verifyPoint: nil) },
                execute: { call, _, _ in
                    if case .pressKey = call { return "Pressed cmd+c in Rex (clipboard updated: 942 chars)." }
                    return "Drag-selected from “How to improve further” to “from the test set.” in Rex."
                },
                confirm: { _, _ in },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await mmLoop.run("drag-select the message and copy it", server: .m6, runtime: mmRT, useLocalGemma: false)
            precondition(step1HadImage && step1HadOCR && step2HadPostDragImage,
                         "Inline multimodal planner must attach image+OCR on Step 1 and post-drag image on Step 2 (img1=\(step1HadImage), ocr1=\(step1HadOCR), img2=\(step2HadPostDragImage))")

            // (8ae) No-op scroll detection on opaque/partial surface + delta omits unchanged screen_text.
            let scrollLoop = VoiceAgentLoop()
            scrollLoop.enableInlineMultimodalVision = true
            var scrollStep = 0
            var step2SawNoopMsg = false
            var step2HadDupImage = false
            var step2OmittedSameOCR = false
            scrollLoop.transport = { body, _ in
                scrollStep += 1
                let raw = String(data: body, encoding: .utf8) ?? ""
                if scrollStep == 1 {
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"scroll\",\"direction\":\"down\",\"done\":false}"}}]}"#.utf8)
                }
                if scrollStep == 2 {
                    step2SawNoopMsg = raw.contains("did not move after scrolling down")
                    // Only Step 1 message should contain the image; Step 2 must NOT attach a duplicate image!
                    let imgCount = raw.components(separatedBy: "base64,").count - 1
                    step2HadDupImage = imgCount > 1
                    // Step 2 delta JSON must omit identical screen_text!
                    let lastUserChunk = raw.components(separatedBy: "Tool result:").last ?? ""
                    step2OmittedSameOCR = !lastUserChunk.contains("screen_text")
                    return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"At bottom.\",\"done\":true}"}}]}"#.utf8)
                }
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"reply\",\"text\":\"Done.\",\"done\":true}"}}]}"#.utf8)
            }
            let fixedOCR: [AgentWorldSnapshot.OCRItem] = [
                .init(id: 1, text: "First line of message", pos: "top", box: "21-80%,15%", x: 400, y: 150, x1: 210, x2: 800),
                .init(id: 2, text: "Last line of message", pos: "bottom", box: "21-70%,80%", x: 400, y: 800, x1: 210, x2: 700),
            ]
            let scrollRT = AgentToolRuntime(
                observe: { _ in
                    AgentWorldSnapshot(
                        frontApp: "Rex", appProfile: "terminal", frontWindow: "dev.local: workspace",
                        environment: .init(readability: "partial", embeddedSurface: false, hasSheetOrDialog: false),
                        tabs: [], controls: [], runningApps: ["Rex"], installedApps: ["Rex"],
                        frontPID: 42, frontWindowID: 420
                    )
                },
                readScreen: { _ in fixedOCR },
                captureScreen: { _ in AgentVisualFrame(jpegData: Data([0xFF, 0xD8, 0xFF]), cleanJpegData: Data([0xFF, 0xD8, 0xFF, 0xE0]), width: 1024, height: 680, bounds: CGRect(x: 0, y: 0, width: 1024, height: 680), windowID: 420, pid: 42, appName: "Rex", redactedCount: 0, verifyPoint: nil) },
                execute: { _, _, _ in "Scrolled down in Rex." },
                confirm: { _, _ in },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            _ = try await scrollLoop.run("scroll down and read", server: .m6, runtime: scrollRT, useLocalGemma: false)
            precondition(step2SawNoopMsg && !step2HadDupImage && step2OmittedSameOCR,
                         "No-op scroll must notify planner, skip duplicate screenshot, and omit identical screen_text (noop=\(step2SawNoopMsg), dupImg=\(step2HadDupImage), omittedOCR=\(step2OmittedSameOCR))")

            // (8af) Opaque/partial OCR content change verifies click cleanly (no false "No observable window change")
            //       AND compound guard catches early click_at with done=true on multi-clause requests.
            precondition(VoiceAgentLoop.isEarlyStepForCompoundGoal(
                call: .clickAt(xPct: 5, yPct: 60),
                utterance: "In Rex, switch to claude, drag-select the last message and copy it, then switch to agy and paste",
                actionsCompleted: 2
            ), "Early click_at on a 4-clause command must trigger compound_continue")
            let ocrChangeLoop = VoiceAgentLoop()
            ocrChangeLoop.enableInlineMultimodalVision = true
            var ocrSwitched = false
            var ocrChangeStep = 0
            ocrChangeLoop.transport = { _, _ in
                ocrChangeStep += 1
                return Data(#"{"choices":[{"message":{"content":"{\"tool\":\"click\",\"target\":\"claude\",\"anchor_id\":1,\"done\":true}"}}]}"#.utf8)
            }
            let ocrChangeRT = AgentToolRuntime(
                observe: { _ in
                    // Identical AX chrome controls before and after — ONLY terminal canvas OCR changes!
                    AgentWorldSnapshot(
                        frontApp: "Rex", appProfile: "terminal", frontWindow: "",
                        environment: .init(readability: "partial", embeddedSurface: false, hasSheetOrDialog: false),
                        tabs: [], controls: [.init(id: "c1", label: "Close", role: "AXButton", x: 20, y: 20)],
                        runningApps: ["Rex"], installedApps: ["Rex"],
                        frontPID: 42, frontWindowID: 420
                    )
                },
                readScreen: { _ in
                    ocrSwitched
                        ? [.init(id: 1, text: "Brand new Claude analysis output", pos: "center", box: "21-88%,30%", x: 400, y: 300)]
                        : [.init(id: 1, text: "claude", pos: "left", box: "3-8%,66%", x: 50, y: 660)]
                },
                captureScreen: { _ in AgentVisualFrame(jpegData: Data([0xFF, 0xD8, 0xFF]), cleanJpegData: Data([0xFF, 0xD8, 0xFF, 0xE0]), width: 896, height: 600, bounds: CGRect(x: 0, y: 0, width: 896, height: 600), windowID: 420, pid: 42, appName: "Rex", redactedCount: 0, verifyPoint: nil) },
                execute: { _, _, _ in ocrSwitched = true; return "Clicked “claude” in Rex." },
                confirm: { _, _ in },
                onProgress: { _ in },
                settleDelay: .zero, verifyRetryDelay: .zero
            )
            let ocrChangeOut = try await ocrChangeLoop.run("Switch to claude", server: .m6, runtime: ocrChangeRT, useLocalGemma: false)
            if case .replied(let msg) = ocrChangeOut {
                precondition(!msg.contains("No observable window change") && ocrChangeStep == 1,
                             "Opaque OCR change must verify click on step 1 without false No observable window change: \(msg)")
            } else {
                preconditionFailure("Expected verified reply, got \(ocrChangeOut)")
            }

            // (8ag) Skip Step-1 inline screenshot on sidebar switch + OCR active-bullet/header detection.
            let sidebarOCR: [AgentWorldSnapshot.OCRItem] = [
                .init(id: 1, text: ">_ dev.local: pi-sandbox", pos: "top-left", box: "4-18%,8%", x: 120, y: 80),
                .init(id: 2, text: "o macOS_agent", pos: "left", box: "2-10%,65%", x: 60, y: 650),
                .init(id: 3, text: "claude", pos: "left", box: "3-7%,66%", x: 50, y: 660),
                .init(id: 4, text: "● macOS_agent", pos: "left", box: "2-10%,68%", x: 60, y: 680),
                .init(id: 5, text: "agy", pos: "left", box: "3-6%,69%", x: 45, y: 690),
            ]
            precondition(VoiceAgentLoop.canSkipStep1ScreenshotForSidebarSwitch(
                utterance: "In Rex, switch to macOS_agent claude, drag-select the last message and copy it",
                ocr: sidebarOCR
            ), "Multi-clause sidebar switch must skip Step-1 inline screenshot when sidebar labels match clause 1")
            precondition(!VoiceAgentLoop.canSkipStep1ScreenshotForSidebarSwitch(
                utterance: "drag-select the last message and copy it",
                ocr: sidebarOCR
            ), "Direct non-switch drag command must NOT skip Step-1 inline screenshot")
            precondition(VoiceAgentLoop.isAlreadyActiveInOCR(
                clickedTarget: "agy", clickedAnchorID: 5, frontWindow: "", ocr: sidebarOCR
            ), "Sidebar child directly under active ● parent header must be detected as already active")
            precondition(VoiceAgentLoop.isAlreadyActiveInOCR(
                clickedTarget: "pi-sandbox", clickedAnchorID: nil, frontWindow: "", ocr: sidebarOCR
            ), "Top canvas header matching clicked target must be detected as already active")
            precondition(!VoiceAgentLoop.isAlreadyActiveInOCR(
                clickedTarget: "claude", clickedAnchorID: 3, frontWindow: "", ocr: sidebarOCR
            ), "Inactive sidebar child under o parent header must NOT be flagged as already active")
        }

        print("AgenticLoopChecks: instant layer, guided step-by-step Yes/No mode, imperative-only negation guard (incl. contrastive X-not-Y), rolling 24s audio window, in-player media verification, Installer/ModelManager + slim JeffV4 + SHA-256 + RAM profile, continuous salience-weighted World Model memory, request identity (35B new/continue/retry), question click-block, bare-homepage & multi-clause & residual-goal continuation, 20-step/16-vision iterative video scrub + un-gridded describe Vision + set_slider/drag/click_at + .noText local Vision, browser-aware open_url + press_key count, Jeff v4 hierarchical schema + EmbeddingGemma 2 hybrid semantic shortlist, SecretRedactor pixel masking, configurable URL API + Keychain/payload/fallback checks, focusedContainer verification, resume from verified step, privacy-safe StepRecord history, DeltaSnapshot cleared/coverage/jitter/window diffs, treeFingerprint + outcome-specific verification + Gemma step 5+ full-snapshot compaction + calm-settle + mismatch hooks, offline local Gemma 4 E2B planner fallback + Qwen-outage failover, window transition OCR reset, dynamic read_screen re-observation, Phase 2B balanced-Jeff fast-path (literal/semantic/escalation/confirm), append-only cross-turn KV prefix cache, Workflow-v2 (Qwen race, GoalChecklist, Blocked-State Guard, Artifact Identity, Wait loop, Jeff Sub-Goal Ranker, Active Menu Surface + Split Button + Bound Target Identity + WF5 Surface-Owner/Region + 36-Control Anchor Survival + Save Destination Guard + Cross-Surface Drag), Qwen activity indicator, post-confirmation continuation, parallel Jeff, Whisper hints, Safari active-tab verify, Order History & Delete safety, look_at_screen Vision + anti-hallucination gate, privacy gate, M5->M6B failover, safety gates, and 22-tool JSON loop passed")
    }
}
