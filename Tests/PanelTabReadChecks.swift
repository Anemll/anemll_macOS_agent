import AppKit

/// Optional integration test. Use the real panel submission path against a
/// running app, without opening a panel, enabling a model or accepting a choice.
/// No tab titles, app names, prompts or URLs are logged.
@main @MainActor
struct PanelTabReadChecks {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let id = args.first,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier:id).first,
              let name = app.localizedName, AXIsProcessTrusted() else {
            print("Provide a running app bundle identifier and grant Accessibility to the test host.")
            exit(2)
        }
        let active = NSWorkspace.shared.frontmostApplication
        let pid = app.processIdentifier
        let worker = GemmaClassifier(executable:URL(fileURLWithPath:"/unavailable"))
        let voice = VoiceControl(model:worker,speechWorker:nil,labelWorker:nil,currentEditor:{ nil }) {
            _,_ in preconditionFailure("Unexpected command execution")
        }
        var runtime = PanelTabController.Runtime()
        runtime.select = { _,_,_ in preconditionFailure("Unexpected tab press") }
        let controller = PanelTabController(voice:voice,model:worker,runtime:runtime)
        defer { voice.shutdown(); controller.invalidate() }
        guard !voice.qwenTest, let read = voice.tabTurn else { exit(3) }
        voice.qwen.snapshot = { _ in preconditionFailure("Unexpected model call") }
        var native = false
        voice.tabTurn = { text in
            guard let result = try await read(text) else { throw VoiceFailure("Native route unavailable.") }
            native = true
            return result
        }
        var reply: String?
        voice.showReply = { reply = $0 }
        voice.typeCommand()
        func ask(_ request: String, check: (String) -> Bool) async {
            native = false
            reply = nil
            let start = ContinuousClock.now
            voice.edit(request)
            voice.submit()
            for _ in 0..<400 where voice.phase != .idle { try? await Task.sleep(for:.milliseconds(5)) }
            guard native, voice.outcome == .success, let reply, check(reply),
                  active == NSWorkspace.shared.frontmostApplication,
                  active == app || voice.tabChoice == nil else {
                print("Native",native,"success",voice.outcome == .success,"reply",reply.map(check) == true,
                      "focus unchanged",active == NSWorkspace.shared.frontmostApplication,
                      "choice",voice.tabChoice != nil,"partial",voice.status.contains("part of"),
                      "app unresolved",voice.status.contains("running app"))
                exit(4)
            }
            print("Native panel reply verified in",start.duration(to:.now))
        }
        guard let before = try? AgentPointer.observeTabs(pid:pid), !before.partial, !before.tabs.isEmpty
        else { print("A complete tab inventory is required."); exit(5) }
        let tabs = before.tabs
        let count = tabs.count == 1 ? "1 tab" : "\(tabs.count) tabs"
        let names: (String) -> Bool = { response in
            response.contains(count) && tabs.prefix(5).allSatisfy { response.contains(String($0.title.prefix(44))) }
        }
        print("Tab count",tabs.count,"background",active != app)
        await ask("Look at tabs in \(name)",check:names)
        await ask("How many opens?") { $0.contains(count + " open") }
        await ask("What the name?",check:names)
        if tabs.count >= 3 {
            await ask("What is the name of tab three in \(name)?") {
                $0.contains("Tab 3") && $0.contains(String(tabs[2].title.prefix(120)))
            }
        }
        if args.count == 2 {
            let matches = tabs.indices.filter { tabs[$0].title.localizedCaseInsensitiveContains(args[1]) }
            guard matches.count == 1, let target = matches.first else {
                print("Supply a unique tab fragment."); exit(6)
            }
            await ask("Switch to the \(args[1]) tab in \(name)") {
                $0.contains("Tab \(target + 1)") && $0.contains(String(tabs[target].title.prefix(120))) &&
                    (tabs[target].selected || (active == app ? voice.tabChoice?.title == tabs[target].title : $0.contains("forward")))
            }
        }
        guard let after = try? AgentPointer.observeTabs(pid:pid),
              after.identity == before.identity, after.tabs.map(\.identity) == tabs.map(\.identity),
              after.tabs.map(\.selected) == tabs.map(\.selected), NSWorkspace.shared.frontmostApplication == active
        else { print("The inventory, selected tab or foreground app changed."); exit(7) }
        print("Read-only check passed. No activation, tab change or model call.")
    }
}
