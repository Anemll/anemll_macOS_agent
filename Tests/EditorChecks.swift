import AppKit
import WebKit

// A real Mac editor and an offline, scriptable search form. No test ever
// sends keystrokes or text to an application other than the child process.
@main @MainActor
struct EditorChecks {
    struct Failure: Error { let reason:String; init(_ msg:String) { reason = msg } }
    static func fixture() {
        NSApp.finishLaunching()
        let window = NSWindow(contentRect:NSRect(x:120,y:145,width:600,height:370),
                              styleMask:[.titled],backing:.buffered,defer:false)
        window.animationBehavior = .none
        window.title = "Local input tests"
        let text = NSTextView(frame:NSRect(x:35,y:120,width:520,height:135))
        text.isRichText = false
        text.string = "Before  after"
        window.contentView!.addSubview(text)
        let password = NSSecureTextField(frame:NSRect(x:35,y:45,width:260,height:28))
        window.contentView!.addSubview(password)
        let web = WKWebView(frame:window.contentView!.bounds)
        let html = """
          <meta http-equiv="Content-Security-Policy" content="default-src 'none'; form-action 'none'">
          <form role="search">
            <input aria-label="Search or ask a question" role="combobox" type=text>
            <span style="display:inline-block;width:90px"></span><button type=button>Search</button>
          </form>
          """
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
        window.makeFirstResponder(text)
        text.setSelectedRange(.init(location:7,length:0))
        DispatchQueue.global().async {
            while let command = readLine() {
                DispatchQueue.main.async {
                    func send(_ ok:Bool) { FileHandle.standardOutput.write(Data([ok ? 1:0])) }
                    switch command {
                    case "selected": text.setSelectedRange(.init(location:1,length:2))
                    case "other": text.setSelectedRange(.init(location:2,length:0))
                    case "caret": text.setSelectedRange(.init(location:7,length:0))
                    case "secure": window.makeFirstResponder(password)
                    case "value": send(text.string == "Before reanalyze last session after"); return
                    case "web":
                        window.contentView = web
                        web.loadHTMLString(html,baseURL:URL(string:"https://example.org/"))
                    case "check","duplicate","observe","sent":
                        let script = [
                            "check":"document.querySelector('input').value === 'ANEMLL' && !window.sent",
                            "observe":"document.querySelector('button').onclick = () => window.sent = true; true",
                            "duplicate":"document.querySelector('input').after(document.querySelector('input').cloneNode()); true",
                            "sent":"window.sent === true"][command]!
                        web.evaluateJavaScript(script) { value,_ in send(value as? Bool == true) }
                        return
                    default: break
                    }
                    send(true)
                }
            }
            exit(0)
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+25) { exit(0) }
        RunLoop.main.run()
    }

    static func main() async {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        if CommandLine.arguments.last == "--child" { fixture(); return }
        do { try await exercise() }
        catch { print("Editor test failed",error); exit(1) }
    }

    static func exercise() async throws {
        let old = NSWorkspace.shared.frontmostApplication
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = Bundle.main.executableURL
        child.arguments = ["--child"]
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        let pid = child.processIdentifier
        defer {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { old?.activate(options:[]) }
            if child.isRunning { child.terminate() }
        }
        func perform(_ cmd:String) async throws {
            input.fileHandleForWriting.write(Data((cmd+"\n").utf8))
            guard output.fileHandleForReading.readData(ofLength:1).first == 1 else { throw Failure(cmd) }
            try await Task.sleep(for:.milliseconds(85))
        }
        try await perform("ready")
        for _ in 0..<40 where NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            try await Task.sleep(for:.milliseconds(50))
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { throw Failure("child not frontmost") }
        try await Task.sleep(for:.milliseconds(200))
        let initial = try AgentPointer.focusedEditor(pid:pid)
        try await perform("other")
        do { try AgentPointer.typeInEditor(initial,text:"wrong"); throw Failure("stale caret") }
        catch is AgentPointer.Failure {}
        try await perform("selected")
        guard (try? AgentPointer.focusedEditor(pid:pid)) == nil else { throw Failure("selection") }
        try await perform("caret")
        let current = try AgentPointer.focusedEditor(pid:pid)
        try AgentPointer.typeInEditor(current,text:"reanalyze last session")
        try await perform("value")
        try await perform("secure")
        guard (try? AgentPointer.focusedEditor(pid:pid)) == nil else { throw Failure("secure") }
        print("Caret insertion, existing draft, selection, stale caret and secure-field checks passed")
        try await perform("web")
        for _ in 0..<40 {
            if (try? AgentPointer.documentID(pid:pid)) != nil { break }
            try await Task.sleep(for:.milliseconds(60))
        }
        try await perform("observe")
        let field = try AgentPointer.searchTarget(pid:pid,address:false)
        guard field.submit != nil else { throw Failure("no submit") }
        guard try !AgentPointer.fillSearch(field,text:"ANEMLL",submit:false) else { throw Failure("unexpected submission") }
        try await perform("check")
        let fresh = try AgentPointer.searchTarget(pid:pid,address:false)
        do { _ = try AgentPointer.fillSearch(fresh,text:"replace",submit:true); throw Failure("overwrote text") }
        catch is AgentPointer.Failure {}
        try await perform("check")
        guard try AgentPointer.fillSearch(fresh,text:"ANEMLL",submit:true) else { throw Failure("submit") }
        try await perform("sent")
        try await perform("duplicate")
        guard (try? AgentPointer.searchTarget(pid:pid,address:false)) == nil else { throw Failure("duplicate fields") }
        print("WebKit search landmark, verified edit, separate submit, draft and duplicate checks passed")
    }
}
