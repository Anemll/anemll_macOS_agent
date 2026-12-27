import AppKit

// Compatibility observer for older binaries. Read only the ANEMLL command
// panel, never the editor value, other applications or the microphone.
@main struct PanelTrace {
    static func get(_ element: AXUIElement, _ key: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element,key as CFString,&value) == .success ? value : nil
    }
    static func main() {
        guard CCTrace.enabled, AXIsProcessTrusted(),
              let host = NSRunningApplication.runningApplications(withBundleIdentifier:"com.anemll.AnemllAgentHost").first,
              let url = host.bundleURL, let bundle = Bundle(url:url),
              let version = bundle.infoDictionary?["CFBundleVersion"] as? String, let build = Int(version),
              build == 22 else { print("Needs build 22, Accessibility and --cc-trace"); exit(2) }
        let root = AXUIElementCreateApplication(host.processIdentifier)
        AXUIElementSetMessagingTimeout(root,0.1)
        CCTrace.event("observer.attached",["build":build,"pid":Int(host.processIdentifier)])
        var last = [String:Int]()
        let start = ContinuousClock.now
        var beat = start
        while !host.isTerminated && start.duration(to:.now) < .seconds(1800) {
            autoreleasepool {
                var summary = ["panel":0,"listening":0,"has_input":0,"switch_offered":0,"qwen":0]
                var status: StaticString = "panel.closed"
                var answer: StaticString = "qwen.off"
                func collect(_ item: AXUIElement, _ depth: Int) {
                    guard depth < 8 else { return }
                    let key = get(item,"AXIdentifier") as? String ?? ""
                    switch key {
                    case "ANEMLL.commandStop": summary["listening"] = 1
                    case "ANEMLL.commandInput": return
                    case "ANEMLL.commandRun": summary["has_input"] = 1
                    case "ANEMLL.switchTab": summary["switch_offered"] = 1
                    case "ANEMLL.commandStatus":
                        let s = (get(item,"AXValue") as? String ?? "").lowercased()
                        if s.contains("didn’t hear") || s.contains("did not hear") { status = "speech.not_heard" }
                        else if s.contains("recognition") { status = "speech.recognition_status" }
                        else if s.contains("permission") || s.contains("access required") { status = "speech.permission" }
                        else if s.contains("no matching") { status = "command.no_match" }
                        else if s.contains("microphone") && s.contains("unavailable") { status = "mic.unavailable" }
                        else if s.contains("listening") || s.contains("mute") { status = "speech.status" }
                        else if s.contains("tab") { status = "tabs.status" }
                        else if s.contains("interpret") { status = "command.interpreting" }
                        else if s.contains("finishing") { status = "speech.finishing" }
                        else { status = "panel.other_status" }
                    case "ANEMLL.qwenServer":
                        let value = (get(item,"AXTitle") as? String ?? "") + (get(item,"AXDescription") as? String ?? "")
                        summary["qwen"] = value.contains("M6") ? 6 : value.contains("M5") ? 5 : 1
                    case "ANEMLL.qwenStatus":
                        let s = (get(item,"AXValue") as? String ?? "").lowercased()
                        if let m = s.firstMatch(of:#/\b([0-9]{1,5}) ms\b/#) { summary["qwen_ms"] = Int(m.1) }
                        if s.hasPrefix("checking") { answer = "qwen.checking" }
                        else if s.hasPrefix("no match") { answer = "qwen.no_match" }
                        else if s.hasPrefix("timeout") { answer = "qwen.timeout" }
                        else if s.hasPrefix("offline") { answer = "qwen.offline" }
                        else if s.hasPrefix("local only") { answer = "qwen.excluded" }
                        else if s.hasPrefix("answer") { answer = "qwen.answer" }
                        else if s.hasPrefix("ready") { answer = "qwen.ready" }
                        else if s.hasPrefix("no valid") { answer = "qwen.invalid" }
                        else { answer = "qwen.status" }
                    default: break
                    }
                    for child in get(item,"AXChildren") as? [AXUIElement] ?? [] { collect(child,depth+1) }
                }
                for window in get(root,"AXWindows") as? [AXUIElement] ?? [] {
                    guard get(window,"AXIdentifier") as? String == "ANEMLL.commandPanel" ||
                            get(window,"AXTitle") as? String == "ANEMLL Command" else { continue }
                    status = "panel.ready"
                    summary["panel"] = 1
                    collect(window,0)
                }
                var key = summary
                key["status"] = status.description.hashValue
                key["answer"] = answer.description.hashValue
                if last != key || beat.duration(to:.now) >= .seconds(30) {
                    CCTrace.event(status,summary)
                    if summary["qwen"] != 0 { CCTrace.event(answer) }
                    last = key
                    beat = .now
                }
            }
            Thread.sleep(forTimeInterval:0.23)
        }
        CCTrace.event("observer.stopped")
        Thread.sleep(forTimeInterval:0.1)
    }
}
