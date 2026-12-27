import Foundation
import ApplicationServices
import Cocoa
import Network

@MainActor
final class HostViewModel: ObservableObject {
    private static let bindHost = "127.0.0.1"
    private static let serverPort: UInt16 = 8765

    let voice: VoiceControl
    private let tabs: PanelTabController
    @Published var serverRunning: Bool = false
    @Published private(set) var clientGrants: [ClientGrant] = []
    private var copiedGrant: (id: UUID?, change: Int)?
    private var clipboardExpiry: Task<Void, Never>?
    private let credentialBoard: NSPasteboard
    @Published private(set) var agentActivity: AgentPointer.Activity?
    @Published var token: String = UUID().uuidString
    @Published var lastStatus: String = "Idle"

    @Published var screenCaptureAllowed: Bool = false
    @Published var accessibilityAllowed: Bool = false

    // Onboarding state
    @Published var showOnboarding: Bool = false
    @Published var onboardingStep: Int = 0

    // Skill sync
    @Published var skillNeedsSync: Bool = false
    private var server: LocalHTTPServer?
    private var cursorOverlay: CursorOverlay? { didSet { tabs.cursorOverlay = cursorOverlay } }

    var serverAddress: String {
        "\(Self.bindHost):\(Self.serverPort)"
    }

    private func debugURL(viewerToken: String) -> String? {
        var components = URLComponents()
        components.scheme = "http"
        components.host = Self.bindHost
        components.port = Int(Self.serverPort)
        components.path = "/debug"
        components.queryItems = [URLQueryItem(name: "token", value: viewerToken)]
        return components.url?.absoluteString
    }

    @Published var showAgentCursor = true {
        didSet { cursorOverlay?.enabled = showAgentCursor }
    }

    @Published var allowSystemInput = false {
        didSet { server?.setSystemInputAllowed(allowSystemInput) }
    }

    init(credentialBoard: NSPasteboard = .general) {
        self.credentialBoard = credentialBoard
        let model = GemmaClassifier()
        voice = VoiceControl(model: model, execute: { command, target in
            return try await ActionCoordinator.shared.perform {
                try await VoiceActions.execute(command, atStart: target)
            }
        })
        tabs = PanelTabController(voice: voice, model: model)
        // Check permissions on startup (inline to avoid MainActor isolation issue in init)
        screenCaptureAllowed = CGPreflightScreenCaptureAccess()
        accessibilityAllowed = AXIsProcessTrusted()
        // Check if onboarding needed
        if !screenCaptureAllowed || !accessibilityAllowed {
            showOnboarding = true
            onboardingStep = screenCaptureAllowed ? 1 : 0
        }
        checkSkillSync()
    }

    func suspendPanel() {
        voice.dismiss()
        clearClientCopy()
        server?.revokeViewer()
        allowSystemInput = false
    }

    private func checkOnboardingNeeded() {
        // Show onboarding if any permission is missing
        if !screenCaptureAllowed || !accessibilityAllowed {
            showOnboarding = true
            onboardingStep = screenCaptureAllowed ? 1 : 0  // Start at first missing permission
        }
    }

    func advanceOnboarding() {
        refreshPermissions()
        if onboardingStep == 0 && screenCaptureAllowed {
            onboardingStep = 1
        } else if onboardingStep == 1 && accessibilityAllowed {
            onboardingStep = 2  // Complete
            showOnboarding = false
            // Auto-start server when permissions are granted
            if !serverRunning {
                startServer()
            }
        }
    }

    func skipOnboarding() {
        showOnboarding = false
    }

    func rotateToken() {
        clearClientCopy()
        token = UUID().uuidString
        server?.setBearerToken(token)
        clientGrants = []
        lastStatus = "Rotated token"
    }

    // Child tokens are never displayed in the panel, in model context or in logs.
    func createClient(name: String, scopes: Set<ClientScope>) throws {
        guard serverRunning, let server else { throw VoiceFailure("Start the server first.") }
        let (grant, secret) = try server.issueGrant(name: name, scopes: scopes)
        guard copyCredential(secret, id: grant.id) else {
            server.revokeGrant(id: grant.id)
            throw VoiceFailure("The token could not be copied. No client was added.")
        }
        clientGrants = server.clientGrants
    }

    func copyOwnerCredential(debug: Bool = false) {
        let value: String
        if debug {
            guard let server, let secret = try? server.issueViewerToken(), let url = debugURL(viewerToken: secret) else {
                lastStatus = "Start the server to use the debug viewer."
                return
            }
            value = url
        } else { value = token }
        if copyCredential(value, id: nil) {
            lastStatus = debug ? "Debug link valid for 5 minutes. Copied for 60 seconds." : "Token copied for 60 seconds"
        } else {
            if debug { server?.revokeViewer() }
            lastStatus = "Could not copy to the clipboard."
        }
    }

    private func copyCredential(_ secret: String, id: UUID?) -> Bool {
        let board = credentialBoard
        let item = NSPasteboardItem()
        guard item.setString(secret, forType: .string),
              item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")),
              item.setData(Data(), forType: .init("org.nspasteboard.TransientType")) else { return false }
        clearClientCopy()
        board.clearContents()
        guard board.writeObjects([item]) else { return false }
        let change = board.changeCount
        copiedGrant = (id, change)
        // Anchor expiry at the copy, even if the main actor is busy before
        // the task starts. Do not coalesce this with a later wake-up.
        let deadline = ContinuousClock.now + .seconds(60)
        clipboardExpiry = Task { [weak self] in
            do { try await Task.sleep(until: deadline, tolerance: .zero) } catch { return }
            guard !Task.isCancelled, self?.copiedGrant?.change == change else { return }
            self?.clearClientCopy()
        }
        return true
    }

    private func clearClientCopy() {
        clipboardExpiry?.cancel()
        clipboardExpiry = nil
        if let copy = copiedGrant, credentialBoard.changeCount == copy.change {
            credentialBoard.clearContents()
        }
        copiedGrant = nil
    }

    func revokeClient(_ id: UUID) {
        if copiedGrant?.id == id { clearClientCopy() }
        server?.revokeGrant(id: id)
        clientGrants = server?.clientGrants ?? []
    }

#if HOST_MENU_TESTS
    /// Test only. No listener, command hot key, system clipboard or live client.
    func attachFixture(_ fixture: LocalHTTPServer) {
        server = fixture
        serverRunning = true
        showOnboarding = false
    }
#endif

    func startServer() {
        guard server == nil else { return }
        do {
            let overlay = CursorOverlay()
            overlay.onActivity = { [weak self] activity in self?.agentActivity = activity }
            overlay.enabled = showAgentCursor
            let s = LocalHTTPServer(bindHost: Self.bindHost, port: Self.serverPort,
                                    bearerToken: token, pointer: overlay.pointer)
            s.onWillAct = { [weak self] in self?.tabs.invalidate() }
            s.openBackgroundURL = { url in
                let workspace = NSWorkspace.shared
                guard let safari = workspace.urlForApplication(withBundleIdentifier: "com.apple.Safari") else {
                    throw AutomationInput.Failure(503, "browser_unavailable", "Safari is unavailable.")
                }
                let config = NSWorkspace.OpenConfiguration()
                config.activates = false
                config.promptsUserIfNeeded = false
                config.addsToRecentItems = false
                _ = try await workspace.open([url], withApplicationAt: safari, configuration: config)
            }
            s.onLog = { msg in
                print("[LocalHTTPServer] \(msg)")
            }
            s.onState = { [weak self, weak s] state in
                Task { @MainActor in
                    guard let self, let s, self.server === s else { return }
                    self.handleServerState(state)
                }
            }
            try s.start()
            server = s
            cursorOverlay = overlay
            serverRunning = true
            lastStatus = "Starting server..."
        } catch {
            serverRunning = false
            server = nil
            if isPortInUseError(error) {
                lastStatus = portInUseStatus()
                presentPortInUseAlert()
            } else {
                lastStatus = "Server failed: \(error)"
            }
        }
    }

    func stopServer() {
        allowSystemInput = false
        tabs.invalidate()
        server?.stop()
        clearClientCopy()
        clientGrants = []
        server = nil
        serverRunning = false
        cursorOverlay?.stop()
        cursorOverlay = nil
        lastStatus = "Server stopped"
    }

    func refreshPermissions() {
        voice.refresh()
        // Screen capture
        let wasAllowed = screenCaptureAllowed
        screenCaptureAllowed = CGPreflightScreenCaptureAccess()
        if screenCaptureAllowed && !wasAllowed {
            ScreenCaptureBackend.prewarmPermission()
        }

        // Accessibility
        accessibilityAllowed = AXIsProcessTrusted()
        if !accessibilityAllowed { tabs.invalidate(); tabs.world.invalidate() }
    }

    func requestScreenCapture() {
        // Ensure the system permission dialog isn't hidden behind another app's window.
        NSApp.activate(ignoringOtherApps: true)

        // Will prompt the user (macOS may require app restart after granting).
        _ = CGRequestScreenCaptureAccess()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.refreshPermissions()
            self?.lastStatus = "Screen Recording: respond to the macOS permission dialog"
        }
    }

    func requestAccessibility() {
        // Ensure the system permission dialog isn't hidden behind another app's window.
        NSApp.activate(ignoringOtherApps: true)

        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(opts)
        if !trusted {
            // Also trigger CoreGraphics PostEvent TCC registration and an AX probe —
            // on macOS 15–27 after a tccutil reset or signing-identity change,
            // AXIsProcessTrustedWithOptions alone may not re-insert the app row into
            // System Settings -> Privacy & Security -> Accessibility.
            _ = CGRequestPostEventAccess()
            var focused: CFTypeRef?
            _ = AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString, &focused)

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
                guard let self else { return }
                self.refreshPermissions()
                if !self.accessibilityAllowed {
                    self.openSystemSettingsAccessibility()
                    self.lastStatus = "Accessibility: enable AnemllAgentHost in System Settings (or click + to add it)"
                }
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.refreshPermissions()
            }
        }
    }

    func resetPermissions() {
        voice.cancel()
        let bundleID = Bundle.main.bundleIdentifier ?? "com.anemll.AnemllAgentHost"
        lastStatus = "Resetting permissions..."

        Task.detached { [bundleID] in
            let services = ["ScreenCapture", "Accessibility", "Microphone", "SpeechRecognition"]
            var failures: [String] = []
            for service in services {
                do {
                    try Self.runTCCReset(service: service, bundleID: bundleID)
                } catch {
                    failures.append(service)
                }
            }

            await MainActor.run { [failures] in
                self.refreshPermissions()
                if failures.isEmpty {
                    self.lastStatus = "Reset permissions; quit and relaunch to re-grant"
                } else {
                    self.lastStatus = "Reset failed for: \(failures.joined(separator: ", "))"
                }
            }
        }
    }

    private nonisolated static func runTCCReset(service: String, bundleID: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", service, bundleID]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let msg = String(data: data, encoding: .utf8) ?? "tccutil failed"
            throw NSError(domain: "TCCReset", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    // MARK: - App Restart

    func restartApp() {
        lastStatus = "Restarting..."

        // Get the path to the running app
        guard let appPath = Bundle.main.bundlePath as String? else {
            lastStatus = "Cannot find app path"
            return
        }

        // Use /usr/bin/open to relaunch after a short delay
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.5 && open \"\(appPath)\""]

        do {
            try task.run()
            // Terminate current instance
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                NSApp.terminate(nil)
            }
        } catch {
            lastStatus = "Restart failed: \(error.localizedDescription)"
        }
    }

    func resetAndRestart() {
        voice.cancel()
        let bundleID = Bundle.main.bundleIdentifier ?? "com.anemll.AnemllAgentHost"
        lastStatus = "Resetting permissions and restarting..."

        Task.detached { [bundleID] in
            let services = ["ScreenCapture", "Accessibility", "Microphone", "SpeechRecognition"]
            for service in services {
                try? Self.runTCCReset(service: service, bundleID: bundleID)
            }

            await MainActor.run {
                self.restartApp()
            }
        }
    }

    // MARK: - Skill Sync

    private static let skillPaths = [
        ".claude/skills/anemll-macos-agent/SKILL.md",
        ".codex/skills/custom/anemll-macos-agent/SKILL.md",
        ".agents/skills/anemll-macos-agent/SKILL.md"
    ]

    private var bundledSkill: Data? {
        guard let url = Bundle.main.url(forResource: "SKILL", withExtension: "md", subdirectory: "skills")
        else { return nil }
        return try? Data(contentsOf: url)
    }

    // Content can change without a host version bump. Pi has its own opt-in skill.
    private func checkSkillSync() {
        guard let source = bundledSkill, !source.isEmpty else { skillNeedsSync = false; return }
        let home = FileManager.default.homeDirectoryForCurrentUser
        skillNeedsSync = Self.skillPaths.contains {
            (try? Data(contentsOf: home.appendingPathComponent($0))) != source
        }
    }

    func syncSkill() {
        guard let source = bundledSkill, !source.isEmpty else {
            lastStatus = "Bundled skill not found"
            return
        }
        defer { checkSkillSync() }
        let manager = FileManager.default
        let home = manager.homeDirectoryForCurrentUser
        let backups = home.appendingPathComponent("Library/Application Support/AnemllAgentHost/Skill Backups")
            .appendingPathComponent(UUID().uuidString)
        do {
            for path in Self.skillPaths {
                let destination = home.appendingPathComponent(path)
                if manager.fileExists(atPath: destination.path) {
                    let previous = try Data(contentsOf: destination)
                    if previous == source { continue }
                    let backup = backups.appendingPathComponent(path)
                    try manager.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try previous.write(to: backup, options: .atomic)
                }
                try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try source.write(to: destination, options: .atomic)
            }
            lastStatus = "Updated Claude, Codex and shared skills"
        } catch {
            lastStatus = "Skill sync failed: \(error.localizedDescription)"
        }
    }

    func openSystemSettingsPrivacy() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy") {
            NSWorkspace.shared.open(url)
        }
    }

    func openSystemSettingsScreenRecording() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func openSystemSettingsAccessibility() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Update CLAUDE.md Token

    func updateClaudeToken() -> Bool {
        let claudeMdPath = NSHomeDirectory() + "/.claude/CLAUDE.md"

        guard FileManager.default.fileExists(atPath: claudeMdPath) else {
            lastStatus = "CLAUDE.md not found"
            return false
        }

        do {
            var content = try String(contentsOfFile: claudeMdPath, encoding: .utf8)

            // Replace the token line using regex
            // Matches: ANEMLL_TOKEN=<any-uuid-format>
            let pattern = #"ANEMLL_TOKEN=[A-F0-9\-]+"#
            let replacement = "ANEMLL_TOKEN=\(token)"

            if let range = content.range(of: pattern, options: .regularExpression) {
                content.replaceSubrange(range, with: replacement)
                try content.write(toFile: claudeMdPath, atomically: true, encoding: .utf8)
                return true
            } else {
                lastStatus = "Token pattern not found in CLAUDE.md"
                return false
            }
        } catch {
            lastStatus = "Failed to update CLAUDE.md: \(error.localizedDescription)"
            return false
        }
    }

    // MARK: - Port Diagnostics

    private func isPortInUseError(_ error: Error) -> Bool {
        if let nwError = error as? NWError {
            if case .posix(let posix) = nwError {
                return posix == .EADDRINUSE
            }
        }

        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EADDRINUSE) {
            return true
        }

        return nsError.localizedDescription.lowercased().contains("address already in use")
    }

    private func presentPortInUseAlert() {
        let alert = NSAlert()
        alert.messageText = "Port \(Self.serverPort) is already in use"
        alert.informativeText = portInUseStatus()
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func portInUseStatus() -> String {
        """
Another app is listening on \(serverAddress).

To find the process:
lsof -nP -iTCP:\(Self.serverPort) -sTCP:LISTEN

If nothing shows, macOS may require sudo:
sudo lsof -nP -iTCP:\(Self.serverPort) -sTCP:LISTEN

Quit that app (or the extra AnemllAgentHost instance) and try again.
"""
    }

    private func handleServerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            serverRunning = true
            lastStatus = "Server started"
        case .failed(let error):
            stopServer()
            if isPortInUseError(error) {
                lastStatus = portInUseStatus()
                presentPortInUseAlert()
            } else {
                lastStatus = "Server failed: \(error)"
            }
        case .cancelled:
            stopServer()
        default:
            break
        }
    }
}
