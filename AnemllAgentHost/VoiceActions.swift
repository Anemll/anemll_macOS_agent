import Cocoa
import Darwin

// The interactive Pi extension publishes a random, per-session terminal title.
// Read only that title, never the terminal contents. The identity must be the
// same at activation and delivery, even if the user switches terminal tabs.
struct PiVoiceTarget: Equatable, Sendable {
    let pid: pid_t
    let id: String

    @MainActor static func current() -> PiVoiceTarget? {
        guard AXIsProcessTrusted(), let application = VoiceActions.foregroundApplication(),
              let bundle = application.bundleIdentifier,
              ["com.apple.Terminal","com.googlecode.iterm2","com.mitchellh.ghostty","org.wezfurlong.wezterm",
               "dev.warp.Warp-Stable","net.kovidgoyal.kitty","org.alacritty"].contains(bundle) else { return nil }
        let app = AXUIElementCreateApplication(application.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.3)
        var focused: CFTypeRef?, title: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app,kAXFocusedWindowAttribute as CFString,&focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID(),
              AXUIElementCopyAttributeValue(focused as! AXUIElement,kAXTitleAttribute as CFString,&title) == .success,
              let text = title as? String, let id = identifier(text) else { return nil }
        return PiVoiceTarget(pid:application.processIdentifier, id:id)
    }

    static func identifier(_ title: String) -> String? {
        guard let match = try? NSRegularExpression(pattern: #"\bCC-([a-f0-9]{16})\b"#) else { return nil }
        let results = match.matches(in:title,range:NSRange(title.startIndex...,in:title))
        guard results.count == 1, let range = Range(results[0].range(at:1),in:title) else { return nil }
        return String(title[range])
    }

    func deliver(_ text: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        try Task.checkCancellation()
        let failure = VoiceFailure("Pi did not confirm the draft. Check its editor before retrying.")
        let path = home.appendingPathComponent(".pi/agent/voice/\(id).sock").path
        var address = sockaddr_un()
        guard Self.identifier("CC-" + id) == id, VoiceCommand.usableText(text),
              path.utf8.count < MemoryLayout.size(ofValue:address.sun_path) else { throw failure }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw failure }
        defer { Darwin.close(fd) }
        var timeout = timeval(tv_sec:1,tv_usec:0)
        var yes: Int32 = 1
        guard setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&yes,socklen_t(MemoryLayout.size(ofValue:yes))) == 0,
              setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout<timeval>.size)) == 0 else { throw failure }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from:path.utf8) }
        let result = withUnsafePointer(to:&address) { ptr in
            ptr.withMemoryRebound(to:sockaddr.self,capacity:1) { Darwin.connect(fd,$0,socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        var user: uid_t = 0
        var group: gid_t = 0
        guard result == 0 else { throw VoiceFailure("Pi is no longer connected. Run /mac voice in the active tab.") }
        guard getpeereid(fd,&user,&group) == 0, user == geteuid() else { throw failure }
        let data = try JSONEncoder().encode(text)
        try Task.checkCancellation()
        let written = data.withUnsafeBytes { Darwin.send(fd,$0.baseAddress,$0.count,0) }
        guard written == data.count, shutdown(fd,SHUT_WR) == 0 else { throw failure }
        var ack = [UInt8](repeating:0,count:32)
        let length = Darwin.recv(fd,&ack,32,MSG_WAITALL)
        guard length > 0 else { throw VoiceFailure("Pi did not answer in time. Check its editor before retrying.") }
        switch String(decoding:ack.prefix(length),as:UTF8.self) {
        case "ok": return
        case "draft": throw VoiceFailure("Pi already has a draft. Nothing was replaced.")
        case "busy": throw VoiceFailure("Pi is busy. Wait until it finishes.")
        default: throw failure
        }
    }
}

@MainActor
enum VoiceActions {
    // A keyboard-focused command field can temporarily make this menu-bar
    // agent active. Resolve the first ordinary window behind the panel then.
    static func foregroundApplication() -> NSRunningApplication? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        if app.processIdentifier != getpid() { return app }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],
            kCGNullWindowID) as? [[String:Any]] ?? []
        for window in windows where window[kCGWindowLayer as String] as? Int == 0 {
            guard let pid = window[kCGWindowOwnerPID as String] as? Int32, pid != getpid(),
                  let owner = NSRunningApplication(processIdentifier:pid),
                  owner.activationPolicy == .regular else { continue }
            return owner
        }
        return nil
    }

    // Resolve a unique app from standard installation folders only (exact name
    // first, then unique deterministic alias via DesktopDirectory). The
    // generated label cannot specify a path, URL, shell, script or arguments.
    static func application(_ name: String) throws -> URL {
        guard let entry = DesktopDirectory.resolveApp(name) else {
            throw VoiceFailure("No unique installed app named “\(name)”.")
        }
        return entry.url
    }

    static func execute(_ command: VoiceCommand, atStart: PiVoiceTarget?) async throws -> String {
        try Task.checkCancellation()
        switch command {
        case .open(let name):
            let url = try application(name)
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            config.promptsUserIfNeeded = false
            try Task.checkCancellation()
            let application = try await NSWorkspace.shared.openApplication(at:url,configuration:config)
            try Task.checkCancellation()
            let display = url.deletingPathExtension().lastPathComponent
            if !application.isActive {
                if #available(macOS 14, *) { NSApp.yieldActivation(to:application) }
                application.activate(options:[])
            }
            // LaunchServices can return before a previously running app has
            // come forward. Check both foreground ownership and visible UI.
            for _ in 0..<25 {
                if application.isActive && !application.isHidden {
                    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],
                        kCGNullWindowID) as? [[String:Any]] ?? []
                    if windows.contains(where: { window in
                        window[kCGWindowOwnerPID as String] as? Int == Int(application.processIdentifier) &&
                        window[kCGWindowLayer as String] as? Int == 0
                    }) { return "Opened " + display }
                }
                try await Task.sleep(nanoseconds:80_000_000)
            }
            if application.isTerminated { throw VoiceFailure(display + " quit during launch.") }
            throw VoiceFailure(display + (application.isActive
                ? " is active, but no window is visible." : " is running in the background."))
        case .paste(let text):
            guard let atStart, PiVoiceTarget.current() == atStart else {
                throw VoiceFailure("Run /mac voice in Pi and keep that terminal tab active while speaking.")
            }
            let delivery = Task.detached(priority:.userInitiated) { try atStart.deliver(text) }
            try await withTaskCancellationHandler {
                try await delivery.value
            } onCancel: { delivery.cancel() }
            return "Draft inserted in Pi. Press Enter to send."
        }
    }
}
