import Cocoa
import SwiftUI
import Combine

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var viewModel: HostViewModel!
    private var commandPanel: CommandPanel!
    private var customAPIWindow: CustomAPISettingsWindow?
    private var modelManagerWindow: ModelManagerWindow?
    private var aboutWindow: AboutWindow?
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // A second launch from the same installation must not register a
        // competing hotkey or prewarm ScreenCaptureKit a second time.
        let me = NSRunningApplication.current
        if let bundle = me.bundleIdentifier, let path = me.bundleURL, let date = me.launchDate,
           NSRunningApplication.runningApplications(withBundleIdentifier:bundle).contains(where: { other in
               guard !other.isTerminated, other.bundleURL == path, let earlier = other.launchDate else { return false }
               return earlier < date || (earlier == date && other.processIdentifier < me.processIdentifier)
           }) {
            NSApp.terminate(nil)
            return
        }
        viewModel = HostViewModel()
        LocalAppIndex.shared.start()
        Task.detached(priority:.utility) { _ = DesktopDirectory.installedApps() }

        popover = NSPopover()
        popover.contentSize = NSSize(width: 420, height: 540)
        popover.behavior = .transient
        let contentView = ContentView(onHide: { [weak self] in
            self?.popover.performClose(nil)
        })
            .environmentObject(viewModel)
        popover.contentViewController = NSHostingController(rootView: contentView)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = makeStatusBarIcon(isRunning: false)
            button.setAccessibilityLabel("Anemll Agent Host")
            button.setAccessibilityIdentifier("AnemllAgentHost.statusItem")
            button.action = #selector(togglePopover(_:))
            button.target = self
        }

        viewModel.$serverRunning
            .combineLatest(viewModel.$agentActivity.removeDuplicates(),
                           viewModel.$accessibilityAllowed.removeDuplicates(),
                           viewModel.$screenCaptureAllowed.removeDuplicates())
            .receive(on: RunLoop.main)
            .sink { [weak self] isRunning, activity, axOK, scOK in
                let agentReady = (axOK && scOK) || isRunning
                self?.updateStatusIcon(isRunning: agentReady, activity: activity)
            }
            .store(in: &cancellables)

        viewModel.voice.$phase
            .combineLatest(viewModel.voice.$status, viewModel.voice.$qwenActiveKind)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _ in
                guard let self else { return }
                let agentReady = (self.viewModel.accessibilityAllowed && self.viewModel.screenCaptureAllowed) || self.viewModel.serverRunning
                self.updateStatusIcon(isRunning: agentReady, activity: self.viewModel.agentActivity)
            }
            .store(in: &cancellables)
        commandPanel = CommandPanel(voice:viewModel.voice)
        viewModel.voice.showPanel = { [weak self] in
            self?.popover.performClose(nil)
            self?.commandPanel.present(makeKey: true)
        }
        viewModel.voice.showPanelPassive = { [weak self] in
            self?.popover.performClose(nil)
            self?.commandPanel.present(makeKey: false)
        }
        viewModel.voice.showPanelCollapsed = { [weak self] in
            self?.popover.performClose(nil)
            self?.commandPanel.present(makeKey: false, startCollapsed: true)
        }
        viewModel.voice.openSettingsPopover = { [weak self] in
            self?.showPopover()
        }
        viewModel.voice.openCustomAPISettings = { [weak self] in
            guard let self else { return }
            self.popover.performClose(nil)
            if self.customAPIWindow == nil {
                self.customAPIWindow = CustomAPISettingsWindow(voice: self.viewModel.voice)
            }
            self.customAPIWindow?.present()
        }
        viewModel.voice.openModelManager = { [weak self] in
            guard let self else { return }
            self.popover.performClose(nil)
            if self.modelManagerWindow == nil {
                self.modelManagerWindow = ModelManagerWindow(host: self.viewModel, voice: self.viewModel.voice)
            }
            self.modelManagerWindow?.present()
        }
        viewModel.voice.openAbout = { [weak self] in
            guard let self else { return }
            self.popover.performClose(nil)
            if self.aboutWindow == nil {
                self.aboutWindow = AboutWindow()
            }
            self.aboutWindow?.present()
        }
        ModelManager.shared.onModelsUpdated = { [weak self] in
            guard let self else { return }
            self.viewModel.voice.reloadLocalModels()
            #if canImport(CoreAI) && !COMMAND_PANEL_TESTS
            if #available(macOS 27, *) {
                CoreAIWarmupCoordinator.warmAllInPriorityOrder(
                    includeJeff: JeffShadow.enabled && JeffShadow.profile.isNative
                )
            }
            #endif
        }
        func argValue(_ flag: String) -> String? {
            let args = CommandLine.arguments
            guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
            return args[idx + 1]
        }
        if let apiURL = argValue("--api-url"), let apiModel = argValue("--api-model") {
            _ = viewModel.voice.configureCustomAPI(baseURL: apiURL, model: apiModel, activate: true)
        } else if CommandLine.arguments.contains("--qwen-m6b") {
            viewModel.voice.selectQwenServer(.m6b)
            viewModel.voice.setQwenTest(true)
        } else if CommandLine.arguments.contains("--qwen-local") {
            viewModel.voice.selectQwenServer(.m5)
            viewModel.voice.setQwenTest(true)
        } else if CommandLine.arguments.contains("--qwen-test") {
            viewModel.voice.selectQwenServer(.m6)
            viewModel.voice.setQwenTest(true)
        }
        viewModel.voice.start()
        let workspace = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.sessionDidResignActiveNotification,
                      NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification] {
            workspace.publisher(for: event)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.viewModel.suspendPanel() }
                .store(in: &cancellables)
        }
        let manifestToLoad = argValue("--models-manifest") ?? ModelManager.shared.manifestURLString
        if !manifestToLoad.isEmpty {
            Task { @MainActor in
                await ModelManager.shared.loadManifest(from: manifestToLoad)
            }
        }
        let hasExplicitPlannerArg = argValue("--api-url") != nil ||
            CommandLine.arguments.contains("--qwen-test") ||
            CommandLine.arguments.contains("--qwen-m6b") ||
            CommandLine.arguments.contains("--qwen-local")
        let resumeForgeAfterUpdate = UserDefaults.standard.bool(forKey: ManagedForgeSupervisor.resumeAfterUpdateKey)
        let autoStartLocalForge = UserDefaults.standard.bool(forKey: ManagedForgeSupervisor.autoStartKey)
        if resumeForgeAfterUpdate {
            UserDefaults.standard.removeObject(forKey: ManagedForgeSupervisor.resumeAfterUpdateKey)
        }
        if !hasExplicitPlannerArg {
            let mode = ModelManager.shared.plannerMode
            if mode == .customAPI && CustomAPIStore.current.isConfigured {
                viewModel.voice.selectQwenServer(.custom)
                viewModel.voice.setQwenTest(true, userInitiated: false)
                // If the saved remote server is unreachable on boot (e.g. sleeping Mac after
                // an update) while Local Forge (:8081) is ALREADY running locally, switch
                // cleanly to Local Forge instead of stranding the user disconnected.
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let localUp = await ModelManager.shared.forgeSupervisor.probeLocalPort()
                    guard localUp else { return }
                    let remoteState = await QwenAdvisor.Availability.check(.custom)
                    guard remoteState.unavailable,
                          self.viewModel.voice.qwenServer == .custom,
                          self.viewModel.voice.qwenTest,
                          self.viewModel.voice.canChangeServer else { return }
                    self.viewModel.voice.activatePlannerServer(.m5)
                }
            } else if mode == .managedForge,
                      let subpath = ModelManager.shared.selectedForgePackage?.installSubpath,
                      VoiceModelPaths.resolveManagedForge(preferredSubpath: subpath) != nil {
                ModelManager.shared.forgeSupervisor.startIfInstalled(preferredSubpath: subpath)
                viewModel.voice.selectQwenServer(.m5)
                viewModel.voice.setQwenTest(true, userInitiated: false)
            } else if mode != .coreAIOnly || resumeForgeAfterUpdate {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let alreadyUp = await ModelManager.shared.forgeSupervisor.probeLocalPort()
                    if alreadyUp {
                        // Local Forge is already running on :8081 — connect Planner automatically!
                        self.viewModel.voice.selectQwenServer(.m5)
                        self.viewModel.voice.setQwenTest(true, userInitiated: false)
                    } else if (resumeForgeAfterUpdate || autoStartLocalForge) && ModelManager.shared.forgeSupervisor.hasBundledForgeApp {
                        ModelManager.shared.forgeSupervisor.startBundledForgeAppServer()
                        self.viewModel.voice.selectQwenServer(.m5)
                        self.viewModel.voice.setQwenTest(true, userInitiated: false)
                    }
                }
            }
        }
        let isAutomatedRun = CommandLine.arguments.contains("--self-test") || argValue("--run-prompt") != nil
        let forceOnboarding = CommandLine.arguments.contains("--onboarding")
        let needsFirstRunSetup = !isAutomatedRun && (!ModelManager.shared.requiredCoreAIReady || !viewModel.screenCaptureAllowed || !viewModel.accessibilityAllowed)
        if forceOnboarding || needsFirstRunSetup {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.viewModel.voice.openModelManager?()
            }
        }
        if !isAutomatedRun {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(5))
                await AppUpdater.shared.checkForUpdates(quiet: true)
            }
        }
        if CommandLine.arguments.contains("--guided") {
            viewModel.voice.setGuidedMode(true)
        }
        if CommandLine.arguments.contains("--command-panel") {
            viewModel.voice.typeCommand()
        }
        if CommandLine.arguments.contains("--self-test") {
            runSafeSelfTest()
        } else if let prompt = argValue("--run-prompt"), !prompt.isEmpty {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(3))
                let turns = prompt
                    .components(separatedBy: "|")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                for (idx, turn) in turns.enumerated() {
                    guard let voice = self?.viewModel.voice else { return }
                    CCTrace.event("autorun.turn_start", ["index": idx + 1, "total": turns.count])
                    voice.typeCommand()
                    voice.edit(turn)
                    voice.submit()
                    // Wait for the turn to leave .interpreting/.finishing (up to 95 s for long video scrub).
                    let deadline = ContinuousClock.now + .seconds(95)
                    try? await Task.sleep(for: .milliseconds(250))
                    while ContinuousClock.now < deadline {
                        let p = voice.phase
                        if p != .interpreting && p != .finishing { break }
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                    CCTrace.event("autorun.turn_end", ["index": idx + 1, "total": turns.count, "autoscroll": voice.isAutoScrolling ? 1 : 0])
                    if idx + 1 < turns.count {
                        try? await Task.sleep(for: .seconds(2))
                    }
                }
            }
        }

        checkForMultipleInstances()

        // Auto-start server if permissions are granted
        if viewModel.screenCaptureAllowed && viewModel.accessibilityAllowed {
            viewModel.startServer()
            ScreenCaptureBackend.prewarmPermission()
        } else {
            // Auto-show popover if permissions are missing (helps user find the app)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.showPopover()
            }
        }
        #if canImport(CoreAI) && !COMMAND_PANEL_TESTS
        if #available(macOS 27, *) {
            CoreAIWarmupCoordinator.warmAllInPriorityOrder(
                includeJeff: JeffShadow.enabled && JeffShadow.profile.isNative
            )
        }
        #endif
    }

    func applicationWillTerminate(_ notification: Notification) {
        ModelManager.shared.shutdown()
        viewModel?.voice.shutdown()
        viewModel?.stopServer()
    }

    /// Safe, non-destructive live-screen self-test triggered only by `--self-test`.
    /// Exercises world model, live Vision/OCR, negation guard, destructive Yes/No gate,
    /// instant layer (scroll down + up), and concurrent in-process ANE Jeff + anti-hallucination.
    private func runSafeSelfTest() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Exercise direct in-process CoreAI Whisper + EmbeddingGemma 2 alongside Jeff.
            #if canImport(CoreAI) && !COMMAND_PANEL_TESTS
            if #available(macOS 27, *) {
                InProcessWhisper.available()?.warm()
                if let labels = InProcessLabels.available() {
                    Task.detached(priority: .utility) {
                        if let reading = try? await labels.match("Nvidia", labels: ["Finder", "Nvidia", "Safari"], clip: nil) {
                            let bestIdx = reading.scores.enumerated().max(by: { $0.element < $1.element })?.offset ?? -1
                            let bestPct = Int(((reading.scores.max() ?? 0) * 100).rounded())
                            CCTrace.event("selftest.labels", ["best": bestIdx, "score_pct": bestPct, "count": reading.scores.count])
                        }
                    }
                }
            }
            #endif
            // Wait for planner availability + in-process ANE warm-up.
            try? await Task.sleep(for: .seconds(4))
            let voice = self.viewModel.voice
            let prompts: [(text: String, cancelPending: Bool)] = [
                ("What windows are currently open?", false),
                ("Analyze what is visible in the active window", false),
                ("don't close this window", false),
                ("quit Safari", true),
                ("scroll down", false),
                ("scroll up", false),
                ("click Xylophone999", false),
            ]
            CCTrace.event("selftest.start", ["prompts": prompts.count])
            for (idx, item) in prompts.enumerated() {
                CCTrace.event("selftest.prompt", ["index": idx + 1])
                voice.typeCommand()
                voice.edit(item.text)
                voice.submit()
                // Wait for turn to finish (max 25 s per prompt).
                for _ in 0..<250 {
                    try? await Task.sleep(for: .milliseconds(100))
                    if voice.phase == .idle { break }
                }
                if item.cancelPending && voice.awaitingAnswer {
                    voice.cancel()
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
            voice.dismiss()
            CCTrace.event("selftest.done", ["prompts": prompts.count])
        }
    }

    private func checkForMultipleInstances() {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.anemll.AnemllAgentHost"
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard running.count > 1 else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            Task { @MainActor in
                self?.showMultipleInstancesAlert(count: running.count)
            }
        }
    }

    @MainActor
    private func showMultipleInstancesAlert(count: Int) {
        let alert = NSAlert()
        alert.messageText = "Multiple AnemllAgentHost instances detected"
        alert.informativeText = """
        There are \(count) instances running. This can cause port 8765 conflicts or token mismatches.
        Quit extra instances from the menu bar or use Activity Monitor to stop them.
        """
        alert.addButton(withTitle: "OK")
        alert.runModal()
        viewModel.lastStatus = "Multiple instances detected"
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }
        if !popover.isShown {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    @MainActor @objc private func togglePopover(_ sender: AnyObject?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            // Refresh permissions when popover opens
            viewModel.refreshPermissions()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    private func makeStatusBarIcon(isRunning: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: true) { rect in
            let color: NSColor = isRunning ? .systemGreen : NSColor(white: 0.78, alpha: 1.0)
            color.setFill()
            color.setStroke()

            let pad: CGFloat = 1
            let w = rect.width - pad * 2
            let h = rect.height - pad * 2

            // Antenna
            let antennaX = pad + w / 2
            let antennaTop = pad + h * 0.02
            let antennaBot = pad + h * 0.22
            let antennaPath = NSBezierPath()
            antennaPath.lineWidth = 1.4
            antennaPath.move(to: NSPoint(x: antennaX, y: antennaBot))
            antennaPath.line(to: NSPoint(x: antennaX, y: antennaTop))
            antennaPath.stroke()
            // Antenna ball
            let ballR: CGFloat = 1.5
            NSBezierPath(ovalIn: NSRect(x: antennaX - ballR, y: antennaTop - ballR, width: ballR * 2, height: ballR * 2)).fill()

            // Head (rounded rect)
            let headY = pad + h * 0.22
            let headH = h * 0.50
            let headRect = NSRect(x: pad + w * 0.12, y: headY, width: w * 0.76, height: headH)
            let headPath = NSBezierPath(roundedRect: headRect, xRadius: 3, yRadius: 3)
            headPath.lineWidth = 1.4
            headPath.stroke()

            // Eyes
            let eyeY = headY + headH * 0.35
            let eyeW: CGFloat = 2.8
            let eyeH: CGFloat = 2.8
            let leftEyeX = pad + w * 0.30
            let rightEyeX = pad + w * 0.70 - eyeW
            NSBezierPath(ovalIn: NSRect(x: leftEyeX, y: eyeY, width: eyeW, height: eyeH)).fill()
            NSBezierPath(ovalIn: NSRect(x: rightEyeX, y: eyeY, width: eyeW, height: eyeH)).fill()

            // Mouth
            let mouthY = headY + headH * 0.68
            let mouthPath = NSBezierPath()
            mouthPath.lineWidth = 1.2
            mouthPath.move(to: NSPoint(x: pad + w * 0.35, y: mouthY))
            mouthPath.line(to: NSPoint(x: pad + w * 0.65, y: mouthY))
            mouthPath.stroke()

            // Ears (small rects on sides)
            let earW: CGFloat = 2.0
            let earH: CGFloat = 4.0
            let earY = headY + headH * 0.3
            NSBezierPath(roundedRect: NSRect(x: pad + w * 0.05, y: earY, width: earW, height: earH), xRadius: 0.8, yRadius: 0.8).fill()
            NSBezierPath(roundedRect: NSRect(x: pad + w * 0.95 - earW, y: earY, width: earW, height: earH), xRadius: 0.8, yRadius: 0.8).fill()

            // Body (smaller rounded rect below head)
            let bodyY = headY + headH + h * 0.04
            let bodyH = h * 0.22
            let bodyRect = NSRect(x: pad + w * 0.22, y: bodyY, width: w * 0.56, height: bodyH)
            let bodyPath = NSBezierPath(roundedRect: bodyRect, xRadius: 2, yRadius: 2)
            bodyPath.lineWidth = 1.2
            bodyPath.stroke()

            return true
        }
        image.isTemplate = false
        return image
    }

    private func makeStatusBarSymbol(_ name: String, color: NSColor, pointSize: CGFloat = 13, accessibilityDescription: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription)?
            .withSymbolConfiguration(config) else {
            return nil
        }
        image.isTemplate = false
        return image
    }

    /// Compact menu-bar icon pairing the ANEMLL robot logo with a crisp status symbol
    /// (e.g. microphone while listening, sparkles while Qwen/Vision is active) — no wide text label.
    private func makeStatusBarLogoWithSymbol(
        isRunning: Bool,
        symbolName: String,
        symbolColor: NSColor,
        accessibilityDescription: String
    ) -> NSImage {
        let logo = makeStatusBarIcon(isRunning: isRunning)
        guard let badge = makeStatusBarSymbol(symbolName, color: symbolColor, pointSize: 12.5, accessibilityDescription: accessibilityDescription) else {
            return logo
        }
        let gap: CGFloat = 2
        let badgeSize = badge.size
        let totalW = ceil(logo.size.width + gap + max(13, badgeSize.width))
        let totalH: CGFloat = 18
        let combined = NSImage(size: NSSize(width: totalW, height: totalH), flipped: false) { _ in
            logo.draw(in: NSRect(x: 0, y: 0, width: logo.size.width, height: totalH))
            let bx = logo.size.width + gap + (max(13, badgeSize.width) - badgeSize.width) / 2
            let by = (totalH - badgeSize.height) / 2
            badge.draw(in: NSRect(x: bx, y: by, width: badgeSize.width, height: badgeSize.height))
            return true
        }
        combined.isTemplate = false
        combined.accessibilityDescription = accessibilityDescription
        return combined
    }

    private func updateStatusIcon(isRunning: Bool, activity: AgentPointer.Activity?) {
        guard let button = statusItem.button else { return }
        let voice = viewModel.voice
        button.contentTintColor = nil
        if voice.phase != .idle {
            statusItem.length = NSStatusItem.variableLength
            button.title = ""
            button.imagePosition = .imageOnly
            if let qwenKind = voice.qwenActiveKind {
                button.image = makeStatusBarLogoWithSymbol(
                    isRunning: true,
                    symbolName: "sparkles",
                    symbolColor: .systemGreen,
                    accessibilityDescription: "Anemll Agent Host — \(qwenKind)"
                )
                button.toolTip = "Anemll Agent Host — \(qwenKind)"
            } else {
                let isListening = voice.phase == .listening
                let symbolName = isListening ? "mic.fill" : "waveform"
                let accent: NSColor = isListening ? .systemRed : .systemBlue
                let stateText = isListening ? "Listening" : (voice.phase == .interpreting ? "Thinking" : "Voice")
                button.image = makeStatusBarLogoWithSymbol(
                    isRunning: true,
                    symbolName: symbolName,
                    symbolColor: accent,
                    accessibilityDescription: "Anemll Agent Host — \(stateText)"
                )
                button.toolTip = "Anemll Agent Host — \(stateText)"
            }
            return
        }
        statusItem.length = NSStatusItem.squareLength
        button.title = ""
        button.imagePosition = .imageOnly
        guard isRunning, let activity else {
            button.toolTip = "Anemll Agent Host"
            button.image = makeStatusBarIcon(isRunning: isRunning)
            return
        }
        // Keep the status item in place even when the target is completely covered.
        let symbol: String
        switch activity {
        case .read: symbol = "eye.fill"
        case .move: symbol = "cursorarrow"
        case .press: symbol = "hand.tap.fill"
        case .edit: symbol = "pencil"
        case .limit: symbol = "arrow.up.and.down"
        case .up: symbol = "arrow.up.circle.fill"
        case .down: symbol = "arrow.down.circle.fill"
        case .left: symbol = "arrow.left.circle.fill"
        case .right: symbol = "arrow.right.circle.fill"
        }
        let label = "Agent · " + activity.rawValue.replacingOccurrences(of: "_", with: " ")
        button.toolTip = label
        button.image = makeStatusBarSymbol(symbol, color: .systemBlue, accessibilityDescription: label) ?? makeStatusBarIcon(isRunning: true)
    }
}

