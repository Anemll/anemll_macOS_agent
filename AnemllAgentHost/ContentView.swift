import SwiftUI
import AVFoundation
import Carbon.HIToolbox
import CoreGraphics
import ApplicationServices
import IOKit

struct ContentView: View {
    @EnvironmentObject var vm: HostViewModel
    @ObservedObject private var updater = AppUpdater.shared
    @ObservedObject private var modelManager = ModelManager.shared
    @State private var managingClients = false
    @State private var showingHistory = false
    @State private var showMCPBridge = false
    @State private var secureInputHolder: String? = nil
    var onHide: (() -> Void)? = nil

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return "\(version) (\(build))"
    }

    private var agentReady: Bool {
        vm.screenCaptureAllowed && vm.accessibilityAllowed
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 10) {
                // Show onboarding if needed
                if vm.showOnboarding {
                    OnboardingView()
                } else if managingClients && vm.serverRunning {
                    ClientAccessView { managingClients = false }
                } else if showingHistory {
                    PreviousCommandsView(voice: vm.voice, onBack: { showingHistory = false })
                } else {
                    mainContentView
                }
            }
            .padding(12)
            .frame(width: 420)
        }
        .frame(width: 420, height: 540)
        .onAppear {
            vm.refreshPermissions()
            vm.voice.setPopoverOpen(true)
            secureInputHolder = Self.detectSecureInputHolder()
            modelManager.forgeSupervisor.refreshOutdatedForge()
        }
        .onDisappear {
            vm.voice.setPopoverOpen(false)
        }
        .onChange(of: vm.serverRunning) { running in
            if !running { managingClients = false }
        }
    }

    /// Detects if macOS Secure Event Input is currently locked (which blocks global hotkeys
    /// like ⌥A / ⌥Z system-wide) and identifies the holding app when possible.
    private static func detectSecureInputHolder() -> String? {
        guard IsSecureEventInputEnabled() else { return nil }
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { if root != 0 { IOObjectRelease(root) } }
        if root != 0,
           let cfVal = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
           let users = cfVal as? [[String: Any]] {
            for user in users {
                if let pidNum = user["kCGSSessionSecureInputPID"] as? NSNumber {
                    let pid = pid_t(pidNum.intValue)
                    if let app = NSRunningApplication(processIdentifier: pid),
                       let name = app.localizedName, !name.isEmpty {
                        return "\(name) (PID \(pid))"
                    }
                    return "PID \(pid)"
                }
            }
        }
        return "another app"
    }

    private var mainContentView: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header
            HStack(spacing: 6) {
                Text("Anemll Agent Host")
                    .font(.headline)
                Text("v\(appVersion)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Circle()
                    .fill(agentReady ? .green : .orange)
                    .frame(width: 8, height: 8)
                Text(agentReady ? "Ready" : "Setup")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("About") {
                    vm.voice.openAbout?()
                }
                .controlSize(.small)
                .help("About Anemll Agent Host, links, and license agreement")
                Button("Hide") {
                    onHide?()
                }
                .controlSize(.small)
                .help("Hide this menu popover")
            }

            if updater.isBannerVisible {
                UpdateBannerView(updater: updater)
            }

            if let outdated = modelManager.forgeSupervisor.outdatedForge,
               !(vm.voice.qwenTest && vm.voice.qwenServer != .m5) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.octagon.fill")
                            .foregroundStyle(.red)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Outdated ANEMLL Forge (v\(outdated.version)) — Update to v\(VoiceModelPaths.minimumRequiredForgeVersion) Strongly Recommended")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("Pre-\(VoiceModelPaths.minimumRequiredForgeVersion) Forge lacks the fixed visual pyramid KV cache and will cause Vision & planning errors (\(URL(fileURLWithPath: outdated.path).lastPathComponent)\(outdated.isRunning ? " · currently running" : "")).")
                                .font(.caption2)
                                .foregroundStyle(.red.opacity(0.92))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    HStack(spacing: 8) {
                        Button(modelManager.forgeSupervisor.upgradingOutdatedForge ? "Upgrading…" : "Upgrade Forge to v\(VoiceModelPaths.minimumRequiredForgeVersion)") {
                            Task {
                                await modelManager.forgeSupervisor.upgradeOutdatedForgeToBundled()
                                vm.voice.connectLocalForge()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.mini)
                        .disabled(modelManager.forgeSupervisor.upgradingOutdatedForge)
                        Spacer()
                    }
                }
                .padding(8)
                .background(Color.red.opacity(0.14))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.red.opacity(0.65), lineWidth: 1)
                )
                .cornerRadius(6)
            }

            if let holder = secureInputHolder {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "lock.trianglebadge.exclamationmark.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Global shortcuts paused by macOS Secure Input")
                            .font(.caption.weight(.semibold))
                        Text("\(holder) is holding Secure Input, blocking ⌥A and ⌥Z system-wide. Finish any password prompt or relaunch \(holder.components(separatedBy: " (").first ?? "that app").")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    Button("Recheck") {
                        secureInputHolder = Self.detectSecureInputHolder()
                    }
                    .controlSize(.mini)
                }
                .padding(8)
                .background(Color.orange.opacity(0.12))
                .cornerRadius(6)
            }

            if !modelManager.outdatedPackages.isEmpty || modelManager.isDownloadingAny {
                ModelWeightsUpdateBannerView(manager: modelManager) {
                    vm.voice.openModelManager?()
                }
            }

            Divider()

            // Primary section: Local Computer Control Agent
            VoiceSection(voice: vm.voice, onOpenHistory: { showingHistory = true })

            Divider()

            // macOS Permissions & Cursor
            permissionsSection

            Divider()

            // Optional External MCP / HTTP Bridge (collapsed by default)
            serverSection

            // Skill sync warning
            if vm.skillNeedsSync {
                skillSyncSection
            }

            Divider()

            // App-level Footer
            footerSection
        }
    }

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: vm.screenCaptureAllowed ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(vm.screenCaptureAllowed ? .green : .red)
                Text("Screen Recording")
                Spacer()
                if !vm.screenCaptureAllowed {
                    Button("Enable") {
                        vm.openSystemSettingsScreenRecording()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }

            HStack {
                Image(systemName: vm.accessibilityAllowed ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(vm.accessibilityAllowed ? .green : .red)
                Text("Accessibility")
                Spacer()
                if !vm.accessibilityAllowed {
                    Button("Enable") {
                        vm.requestAccessibility()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }

            HStack(spacing: 8) {
                Button("Refresh") {
                    vm.refreshPermissions()
                }
                .font(.caption)

                Toggle("Show agent cursor", isOn: $vm.showAgentCursor)
                    .toggleStyle(.switch)
                    .font(.caption)
                    .help("Show a blue, click-through badge for window reads, scrolling, clicks and edits. Hiding it keeps your mouse independent.")

                Spacer()

                Menu {
                    Toggle("Allow system input until Stop", isOn: $vm.allowSystemInput)
                        .disabled(!vm.serverRunning)
                    Divider()
                    Button("Reset Permissions") {
                        vm.resetPermissions()
                    }
                    Button("Reset & Restart") {
                        vm.resetAndRestart()
                    }
                    Divider()
                    Button("Restart App") {
                        vm.restartApp()
                    }
                    Button("Check for Updates…") {
                        Task { await updater.checkForUpdates(quiet: false) }
                    }
                    .disabled(updater.isBusy)
                    Button("Open Privacy Settings") {
                        vm.openSystemSettingsPrivacy()
                    }
                } label: {
                    Image(systemName: "gear")
                }
                .menuStyle(.borderlessButton)
            }
        }
        .font(.subheadline)
    }

    private var serverSection: some View {
        DisclosureGroup(isExpanded: $showMCPBridge) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Only needed for external coding agents (Claude Code, Codex, MCP clients). Not required for local Computer Control.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                HStack {
                    Button(vm.serverRunning ? "Stop Bridge" : "Start Bridge") {
                        vm.serverRunning ? vm.stopServer() : vm.startServer()
                    }
                    .controlSize(.small)
                    Button("Rotate Token") {
                        vm.rotateToken()
                    }
                    .controlSize(.small)
                    Button("Install Skills") {
                        vm.syncSkill()
                    }
                    .controlSize(.small)
                    .help("Install the Claude, Codex and shared ~/.agents skills")
                    Spacer()
                }

                HStack {
                    Text("Main token").font(.caption).foregroundStyle(.secondary)
                    Text("••••••••").font(.system(.caption, design: .monospaced))
                        .accessibilityLabel("Hidden")
                    Spacer()
                    Button("Copy main token") { vm.copyOwnerCredential() }
                    .font(.caption)
                    .buttonStyle(.borderless)
                    .help("Copy the full-access token for 60 seconds.")
                }

                HStack {
                    Button("Client access…") { managingClients = true }
                        .disabled(!vm.serverRunning)
                        .font(.caption)
                        .buttonStyle(.borderless)
                        .help("Create and revoke limited tokens for individual clients.")
                    Spacer()
                    Button("Copy Debug URL") {
                        vm.copyOwnerCredential(debug: true)
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                    .disabled(!vm.serverRunning)
                    .help("Copy a viewer-only link valid for five minutes. Replaces the previous link.")
                }
            }
            .padding(.top, 4)
        } label: {
            HStack(spacing: 6) {
                Text("External MCP / HTTP Bridge")
                    .font(.subheadline.weight(.medium))
                Text("Optional")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.14))
                    .cornerRadius(4)
                Spacer()
                if vm.allowSystemInput {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Text(vm.serverRunning ? ":8765 On" : "Off")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(vm.serverRunning ? .green : .secondary)
            }
        }
    }

    private var skillSyncSection: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text("Skill update available")
                .font(.caption)
            Spacer()
            Button("Sync") {
                vm.syncSkill()
            }
            .font(.caption)
        }
        .padding(6)
        .background(Color.orange.opacity(0.1))
        .cornerRadius(6)
    }

    private var footerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button("Quit") { NSApp.terminate(nil) }
                    .controlSize(.small)
                Button("Restart") { vm.restartApp() }
                    .controlSize(.small)
                Button(updater.isBusy ? "Checking…" : "Updates") {
                    Task { await updater.checkForUpdates(quiet: false) }
                }
                .controlSize(.small)
                .disabled(updater.isBusy)
                .help("Check Hugging Face for newer notarized builds and install directly")
                Button("About") { vm.voice.openAbout?() }
                    .controlSize(.small)
                    .help("About Anemll Agent Host, links, and license agreement")
                Spacer()
                Button("Hide") { onHide?() }
                    .controlSize(.small)
            }
            Text(vm.lastStatus)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Onboarding View

struct OnboardingView: View {
    @EnvironmentObject var vm: HostViewModel

    var body: some View {
        VStack(spacing: 16) {
            // Header
            HStack {
                Image(systemName: "sparkles")
                    .font(.title2)
                    .foregroundStyle(.blue)
                Text("Welcome to AnemllAgentHost")
                    .font(.headline)
                Spacer()
            }

            Text("The agent uses screen captures and Accessibility to operate controls with its own virtual cursor.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            // Step 1: Screen Recording
            OnboardingStepView(
                stepNumber: 1,
                title: "Screen Recording",
                description: "Required for taking screenshots",
                isComplete: vm.screenCaptureAllowed,
                isCurrent: vm.onboardingStep == 0
            ) {
                // Trigger the macOS prompt. Don't auto-open System Settings here: doing so can
                // steal focus and hide the permission dialog behind Settings.
                vm.requestScreenCapture()
            }

            // Step 2: Accessibility
            OnboardingStepView(
                stepNumber: 2,
                title: "Accessibility",
                description: "Required to press controls and edit text",
                isComplete: vm.accessibilityAllowed,
                isCurrent: vm.onboardingStep == 1
            ) {
                // Trigger the macOS prompt. Don't auto-open System Settings here for the same
                // reason as Screen Recording (it can hide the dialog behind Settings).
                vm.requestAccessibility()
            }

            Spacer()

            // Bottom buttons
            HStack {
                Button("Skip") {
                    vm.skipOnboarding()
                }
                .foregroundStyle(.secondary)

                Spacer()

                Button("Check Permissions") {
                    vm.advanceOnboarding()
                }

                if vm.screenCaptureAllowed && vm.accessibilityAllowed {
                    Button("Done") {
                        vm.showOnboarding = false
                        if !vm.serverRunning {
                            vm.startServer()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            // Show help for stale permissions (when user has likely already enabled but it's not detected)
            StalePermissionHelpView()

            Text("Tip: After enabling, you may need to restart the app")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

struct OnboardingStepView: View {
    let stepNumber: Int
    let title: String
    let description: String
    let isComplete: Bool
    let isCurrent: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            // Status icon
            ZStack {
                Circle()
                    .fill(isComplete ? Color.green : (isCurrent ? Color.blue : Color.gray.opacity(0.3)))
                    .frame(width: 28, height: 28)

                if isComplete {
                    Image(systemName: "checkmark")
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                } else {
                    Text("\(stepNumber)")
                        .font(.caption.bold())
                        .foregroundStyle(isCurrent ? .white : .secondary)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline)
                    .fontWeight(isCurrent ? .semibold : .regular)
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if !isComplete && isCurrent {
                Button("Enable") {
                    action()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            } else if isComplete {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
        }
        .padding(8)
        .background(isCurrent ? Color.blue.opacity(0.05) : Color.clear)
        .cornerRadius(8)
    }
}

// MARK: - Stale Permission Help View

struct StalePermissionHelpView: View {
    @EnvironmentObject var vm: HostViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text("Permission appears enabled but not working?")
                    .font(.caption)
                    .fontWeight(.semibold)
            }

            Text("After reinstalling or rebuilding, macOS caches old permissions. Use 'Reset & Restart' - the app will reappear in System Settings after restart.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            HStack {
                Button("Reset & Restart") {
                    vm.resetAndRestart()
                }
                .font(.caption)
                .buttonStyle(.borderedProminent)

                Button("Open Settings") {
                    // Just open the Privacy pane. Requesting permissions here can trigger system
                    // dialogs that then get hidden behind System Settings.
                    vm.openSystemSettingsPrivacy()
                }
                .font(.caption)
            }
        }
        .padding(8)
        .background(Color.orange.opacity(0.1))
        .cornerRadius(8)
    }
}

private struct VoiceSection: View {
    @ObservedObject var voice: VoiceControl
    @ObservedObject private var forge = ModelManager.shared.forgeSupervisor
    @ObservedObject private var coreAIWarmup = CoreAIWarmupMonitor.shared
    var onOpenHistory: () -> Void = {}
    private enum HotkeyTarget { case toggle, pushToTalk }
    @State private var editingVocabulary = false
    @State private var vocabulary = ""
    @State private var recordingTarget: HotkeyTarget? = nil
    @State private var keyMonitor: Any?
    @State private var hotkeyError: String?

    private var buttonLabel: String {
        switch voice.phase {
        case .idle: return "Listen"
        case .listening: return "Mute"
        default: return "Cancel"
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Label("Computer Control Agent", systemImage: "waveform")
                        .font(.subheadline.bold())
                    Text("Local Voice & Vision (Gemma E2B + Whisper)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 4) {
                    Menu {
                        Button("Record Custom Toggle Shortcut…") {
                            startRecordingHotkey(.toggle)
                        }
                        Divider()
                        ForEach(VoiceShortcut.presets, id: \.label) { preset in
                            Toggle(preset.label, isOn: Binding(
                                get: { voice.hotkey == preset.shortcut },
                                set: { if $0 { hotkeyError = voice.updateHotkey(preset.shortcut) } }
                            ))
                        }
                    } label: {
                        Text(voice.hotkeyDisplay)
                            .font(.caption.monospaced().weight(.semibold))
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)
                    .fixedSize()
                    .help("Toggle Listening shortcut (press to start/stop listening)")

                    Toggle("", isOn: Binding(get: { voice.shortcutEnabled }, set: voice.setShortcut))
                        .labelsHidden()
                        .toggleStyle(.switch).controlSize(.small)
                        .help("Press \(voice.hotkeyDisplay) to toggle listening on or off.")
                }
            }

            // Push-to-Command (hold to speak, release to execute in background — works even when muted)
            HStack(spacing: 6) {
                Image(systemName: "hand.tap")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("Push-to-Command (hold & release)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Button("Record Custom Push-to-Command…") {
                        startRecordingHotkey(.pushToTalk)
                    }
                    Divider()
                    ForEach(VoiceShortcut.pushToTalkPresets, id: \.label) { preset in
                        Toggle(preset.label, isOn: Binding(
                            get: { voice.pushToTalkHotkey == preset.shortcut },
                            set: { if $0 { hotkeyError = voice.updatePushToTalkHotkey(preset.shortcut) } }
                        ))
                    }
                } label: {
                    Text(voice.pushToTalkDisplay)
                        .font(.caption2.monospaced().weight(.semibold))
                }
                .menuStyle(.borderedButton)
                .controlSize(.mini)
                .fixedSize()
                .help("Hold \(voice.pushToTalkDisplay) to speak even while muted; release to execute immediately")

                Toggle("", isOn: Binding(get: { voice.pushToTalkEnabled }, set: voice.setPushToTalk))
                    .labelsHidden()
                    .toggleStyle(.switch).controlSize(.mini)
                    .help("Hold \(voice.pushToTalkDisplay) to speak and release to execute in background.")
            }

            if let target = recordingTarget {
                HStack(spacing: 8) {
                    Image(systemName: "keyboard")
                        .foregroundStyle(Color.accentColor)
                    Text("Press new \(target == .pushToTalk ? "Push-to-Command" : "Toggle") key (e.g. ⌥Z, ⌥Space, or F6)… Esc cancels")
                        .font(.caption2.weight(.medium))
                    Spacer()
                    Button("Cancel") { stopRecordingHotkey() }
                        .controlSize(.mini)
                }
                .padding(6)
                .background(Color.accentColor.opacity(0.12))
                .cornerRadius(6)
            }
            if let hotkeyError {
                Text(hotkeyError)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            if voice.guidedMode {
                HStack(spacing: 6) {
                    Image(systemName: "hand.raised.fill")
                        .foregroundStyle(.orange)
                    Text("Guided Mode is ON · Confirming every step")
                        .font(.caption2.weight(.medium))
                    Spacer()
                    Button("Turn Off") { voice.setGuidedMode(false) }
                        .controlSize(.mini)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.orange.opacity(0.12))
                .cornerRadius(6)
            }

            HStack(spacing: 8) {
                Button(buttonLabel) {
                    if voice.phase == .idle { voice.toggle() }
                    else { voice.cancel() }
                }
                .buttonStyle(.borderedProminent).controlSize(.small)
                if voice.phase == .idle {
                    Button("Type") { voice.typeCommand() }
                        .controlSize(.small)
                        .accessibilityIdentifier("ANEMLL.typeCommand")
                        .help("Open the command panel without using the microphone.")
                }
                if voice.phase == .listening && !voice.transcript.isEmpty {
                    Button("Finish") { voice.submit() }.controlSize(.small)
                }
                Spacer()
                Button("Setup & Models…") { voice.openModelManager?() }
                    .controlSize(.small)
                Menu {
                    Toggle("Preview actions (dry run)",isOn:Binding(get:{voice.previewOnly},set:voice.setPreviewOnly))
                        .disabled(voice.phase != .idle && !(voice.phase == .listening && voice.transcript.isEmpty))
                        .accessibilityIdentifier("ANEMLL.actionPreview")
                    Toggle("Guided mode (confirm every step)",isOn:Binding(get:{voice.guidedMode},set:voice.setGuidedMode))
                        .accessibilityIdentifier("ANEMLL.guidedMode")
                    Toggle("Auto-collapse floating HUD",isOn:Binding(get:{voice.autoCollapseHUD},set:voice.setAutoCollapseHUD))
                        .accessibilityIdentifier("ANEMLL.autoCollapseHUD")
                    Divider()
                    Button("Previous Commands (\(voice.recentCommands.count))…") {
                        onOpenHistory()
                    }
                    Button("Open Transcript Log (CC.log)…") {
                        voice.openTranscriptLog()
                    }
                    Divider()
                    Section("Planner Model") {
                        Toggle(voice.onDevicePlannerLabel, isOn: Binding(
                            get: { !voice.qwenTest },
                            set: { if $0 { voice.setQwenTest(false, userInitiated: true) } }
                        ))
                        .disabled(voice.qwenTest && !voice.canChangeServer)
                        ForEach(QwenAdvisor.Server.visibleCases, id: \.self) { server in
                            Toggle(voice.serverMenuLabel(server), isOn: Binding(
                                get: { voice.qwenTest && voice.qwenServer == server },
                                set: { if $0 { voice.activatePlannerServer(server) } }
                            ))
                            .disabled(!voice.canChangeServer)
                        }
                        Button("Configure Remote / URL API…") { voice.openCustomAPISettings?() }
                            .disabled(!voice.canChangeServer)
                    }
                    Divider()
                    Toggle("Log transcripts locally (CC.log)",isOn:$voice.logTranscripts)
                    Toggle("Use app & window hints",isOn:Binding(
                        get:{ voice.useDesktopHints },set:voice.setDesktopHints)).disabled(voice.phase != .idle)
                    Toggle("Native EmbeddingGemma matching",isOn:Binding(
                        get:{ voice.useNativeIndex },set:voice.setNativeIndex))
                        .disabled(!voice.hasNativeIndex || !voice.useDesktopHints || voice.phase != .idle)
                    Button("Speech vocabulary…") {
                        vocabulary = voice.vocabulary.joined(separator:", ")
                        editingVocabulary = true
                    }.disabled(voice.phase != .idle)
                    Button("Change toggle shortcut (\(voice.hotkeyDisplay))…") {
                        startRecordingHotkey(.toggle)
                    }
                    Button("Change push-to-command (\(voice.pushToTalkDisplay))…") {
                        startRecordingHotkey(.pushToTalk)
                    }
                    Divider()
                    Button("Choose Gemma folder…") { voice.chooseFolder() }.disabled(voice.phase != .idle)
                    Divider()
                    Button("Check for Updates…") {
                        Task { await AppUpdater.shared.checkForUpdates(quiet: false) }
                    }
                    .disabled(AppUpdater.shared.isBusy)
                    Button("Reinstall / Update Forge…") {
                        Task { await AppUpdater.shared.reinstallOrUpdateForge() }
                    }
                    .disabled(AppUpdater.shared.isBusy)
                    Button("Microphone settings…") { openPrivacy("Microphone") }
                    Divider()
                    Button("About Anemll Agent Host…") { voice.openAbout?() }
                } label: {
                    Label("Settings", systemImage: "slider.horizontal.3")
                        .font(.caption)
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .fixedSize()
            }
            HStack(spacing:12) {
                Label("Microphone",systemImage:voice.microphone == .authorized ? "checkmark.circle.fill" : "mic")
                Label("Whisper",systemImage:voice.hasWhisper ? "checkmark.circle.fill" : "exclamationmark.triangle")
                Spacer()
            }
            .font(.caption2).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                let plannerStatus: (dot: Color, text: String, spinning: Bool) = {
                    if voice.qwenTest {
                        if voice.qwenServer == .m5 && forge.isWarmingUp {
                            return (.orange, "Warming up Local Forge…", true)
                        } else if voice.qwenAvailability.unavailable {
                            return (.red, "Disconnected · \(voice.activeServerStatusTitle)", false)
                        } else if voice.qwenAvailability == .online {
                            return (.green, voice.activeServerStatusTitle, false)
                        } else {
                            return (.orange, "Connecting · \(voice.activeServerStatusTitle)", false)
                        }
                    } else if forge.isWarmingUp {
                        return (.orange, "Forge compiling cache…", true)
                    } else {
                        return (voice.hasGemmaSpeech ? .green : .orange, voice.onDevicePlannerLabel, false)
                    }
                }()
                if plannerStatus.spinning {
                    ProgressView().controlSize(.mini).scaleEffect(0.65).frame(width: 10, height: 10)
                } else {
                    Circle().fill(plannerStatus.dot).frame(width: 7, height: 7)
                }
                Text("Planner:")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Menu {
                    Section("Planner Model") {
                        Toggle(voice.onDevicePlannerLabel, isOn: Binding(
                            get: { !voice.qwenTest },
                            set: { if $0 { voice.setQwenTest(false, userInitiated: true) } }
                        ))
                        .disabled(voice.qwenTest && !voice.canChangeServer)
                        ForEach(QwenAdvisor.Server.visibleCases, id: \.self) { server in
                            Toggle(voice.serverMenuLabel(server), isOn: Binding(
                                get: { voice.qwenTest && voice.qwenServer == server },
                                set: { if $0 { voice.activatePlannerServer(server) } }
                            ))
                            .disabled(!voice.canChangeServer)
                        }
                        Divider()
                        Button("Configure Remote / URL API…") { voice.openCustomAPISettings?() }
                            .disabled(!voice.canChangeServer)
                    }
                } label: {
                    Text(plannerStatus.text)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(plannerStatus.dot)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .menuStyle(.borderlessButton)
                .controlSize(.small)
                .help("Active planner model — click to switch between On-Device Gemma E2B, Local ANEMLL Forge, or Remote / URL API.")
                Spacer(minLength: 0)
            }
            if let compileLabel = coreAIWarmup.statusLabel {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.7)
                            .frame(width: 10, height: 10)
                        Text(compileLabel)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                        Spacer()
                    }
                    Text(CoreAIHardware.isAppleM1Family
                         ? "Apple M1 detected: first-run Neural Engine cache compilation takes ~2–5 min. Please don't quit or restart — later starts are instant."
                         : "First-run Apple Neural Engine cache compilation (~1 min). Later starts are instant.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.orange.opacity(0.10))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.orange.opacity(0.45), lineWidth: 0.75)
                )
                .cornerRadius(6)
            }
            if forge.hasBundledForgeApp {
                let localWarming = forge.isWarmingUp
                let localLost = !forge.isLocalServerActive && !localWarming && voice.qwenTest && voice.qwenServer == .m5
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if localWarming {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.7)
                                .frame(width: 10, height: 10)
                        } else {
                            Circle()
                                .fill(forge.isLocalServerActive ? Color.green : (localLost ? Color.red : Color.secondary.opacity(0.45)))
                                .frame(width: 7, height: 7)
                        }
                        Text("Local Forge v\(VoiceModelPaths.installedForgeVersionString()) (:8081)")
                            .font(.caption2.weight(.medium))
                        Text(forge.isLocalServerActive ? "Running" : (localWarming ? forge.warmingStatusLabel : (localLost ? "Disconnected" : "Stopped")))
                            .font(.caption2)
                            .foregroundStyle(forge.isLocalServerActive ? .green : (localWarming ? .orange : (localLost ? .red : .secondary)))
                        Spacer()
                        if forge.isLocalServerActive || localWarming {
                            Button("Stop") {
                                forge.stop(userRequested: true)
                            }
                            .controlSize(.mini)
                        } else {
                            Button("Start") {
                                forge.startBundledForgeAppServer()
                                voice.connectLocalForge()
                            }
                            .controlSize(.mini)
                            .buttonStyle(.borderedProminent)
                        }
                        Button("Open Forge") {
                            _ = forge.openBundledForgeAppUI()
                        }
                        .controlSize(.mini)
                        .help("Open the ANEMLL Forge app window")
                    }
                    if localWarming {
                        Text(CoreAIHardware.isAppleM1Family
                             ? "Apple M1 detected: first-run Forge & Vision cache compilation can take 4–8 min. Please keep Forge running without restarting — future starts take seconds."
                             : "First run or update can take 1–3 min to compile the ANE & visual cache before :8081 is ready.")
                            .font(.caption2)
                            .foregroundStyle(.orange.opacity(0.9))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(localLost ? Color.red.opacity(0.10) : (localWarming ? Color.orange.opacity(0.10) : Color.secondary.opacity(0.08)))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(localLost ? Color.red.opacity(0.45) : (localWarming ? Color.orange.opacity(0.45) : Color.clear), lineWidth: 0.75)
                )
                .cornerRadius(6)
            }
            Text(voice.status).font(.caption).lineLimit(3).fixedSize(horizontal:false,vertical:true)
            if !voice.transcript.isEmpty {
                Text(verbatim:voice.transcript).font(.caption).lineLimit(2).foregroundStyle(.secondary)
            }
        }
        .onAppear {
            voice.refresh()
            Task {
                let online = await forge.probeLocalPort()
                if online && !voice.qwenTest && !voice.userDisabledPlanner && voice.phase == .idle && voice.transcript.isEmpty && ModelManager.shared.plannerMode != .coreAIOnly {
                    voice.selectQwenServer(.m5)
                    voice.setQwenTest(true, userInitiated: false)
                }
            }
        }
        .onDisappear { stopRecordingHotkey() }
        .alert("Speech vocabulary",isPresented:$editingVocabulary) {
            TextField("Names separated by commas",text:$vocabulary)
            Button("Save") { voice.setVocabulary(vocabulary) }
            Button("Cancel",role:.cancel) {}
        } message: {
            Text("Whisper prioritizes the first names that fit its short local prompt. Separate names with commas. Leave blank to clear.")
        }
        .help("Open an app by name. For drafts, run /mac voice in Pi and leave that tab active.")
    }

    private func openPrivacy(_ pane:String) {
        if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane) {
            NSWorkspace.shared.open(url)
        }
    }

    private func startRecordingHotkey(_ target: HotkeyTarget) {
        stopRecordingHotkey()
        hotkeyError = nil
        recordingTarget = target
        let wasToggleEnabled = voice.shortcutEnabled
        let wasPTTEnabled = voice.pushToTalkEnabled
        if wasToggleEnabled { voice.setShortcut(false) }
        if wasPTTEnabled { voice.setPushToTalk(false) }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == UInt16(kVK_Escape) {
                stopRecordingHotkey()
                if wasToggleEnabled { voice.setShortcut(true) }
                if wasPTTEnabled { voice.setPushToTalk(true) }
                return nil
            }
            guard let captured = VoiceShortcut.from(event: event) else {
                hotkeyError = "Include ⌘, ⌥, or ⌃ (or use a Function key like F5/F6)."
                return nil
            }
            stopRecordingHotkey()
            if wasToggleEnabled { voice.setShortcut(true) }
            if wasPTTEnabled { voice.setPushToTalk(true) }
            hotkeyError = (target == .pushToTalk)
                ? voice.updatePushToTalkHotkey(captured)
                : voice.updateHotkey(captured)
            return nil
        }
    }

    private func stopRecordingHotkey() {
        recordingTarget = nil
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }
}

private struct UpdateBannerView: View {
    @ObservedObject var updater: AppUpdater

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch updater.state {
            case .idle:
                EmptyView()
            case .checking:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking Hugging Face for updates…")
                        .font(.caption)
                    Spacer()
                }
            case .upToDate(let version, let build):
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("Up to date · v\(version) (b\(build)) · Forge v\(VoiceModelPaths.installedForgeVersionString())")
                        .font(.caption)
                    Spacer()
                    Button("Reinstall Forge") {
                        Task { await updater.reinstallOrUpdateForge() }
                    }
                    .controlSize(.mini)
                    Button { updater.dismissBanner() } label: {
                        Image(systemName: "xmark").font(.caption2)
                    }
                    .buttonStyle(.plain)
                }
            case .available(let info):
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill")
                            .foregroundStyle(Color.accentColor)
                        Text("Update available: \(info.displayVersion)")
                            .font(.caption.weight(.semibold))
                        if let bytes = info.bytes, bytes > 0 {
                            Text("· \(ModelManager.formatBytes(bytes))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Later") { updater.dismissBanner() }
                            .controlSize(.mini)
                        Button("Update Now") { updater.startUpdate(info) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                    }
                    if let notes = info.notes, !notes.isEmpty {
                        Text(notes)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("Includes ANEMLL Forge v\(info.displayForgeVersion). Keeps macOS permissions and downloaded models.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            case .forgeAvailable(let info):
                HStack(spacing: 6) {
                    Image(systemName: "arrow.down.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("ANEMLL Forge update: v\(info.displayForgeVersion)")
                            .font(.caption.weight(.semibold))
                        Text("Updates bundled Forge directly from Hugging Face without restarting permissions.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Later") { updater.dismissBanner() }
                        .controlSize(.mini)
                    Button("Update Forge") {
                        Task { await updater.reinstallOrUpdateForge(from: info) }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }
            case .downloading(let info, let progress, let written, let total):
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Downloading \(info.displayVersion)…")
                            .font(.caption.weight(.medium))
                        Spacer()
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.caption2.monospacedDigit())
                        Button("Cancel") { updater.cancelDownload() }
                            .controlSize(.mini)
                    }
                    ProgressView(value: progress)
                    if total > 0 {
                        Text("\(ModelManager.formatBytes(written)) / \(ModelManager.formatBytes(total)) from Hugging Face")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            case .downloadingForge(let info, let progress, let written, let total):
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Downloading ANEMLL Forge v\(info.displayForgeVersion)…")
                            .font(.caption.weight(.medium))
                        Spacer()
                        Text("\(Int((progress * 100).rounded()))%")
                            .font(.caption2.monospacedDigit())
                        Button("Cancel") { updater.cancelDownload() }
                            .controlSize(.mini)
                    }
                    ProgressView(value: progress)
                    if total > 0 {
                        Text("\(ModelManager.formatBytes(written)) / \(ModelManager.formatBytes(total)) from Hugging Face")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            case .verifying(let msg), .installing(let msg):
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(msg)
                        .font(.caption)
                    Spacer()
                }
            case .forgeInstalled(let version):
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("ANEMLL Forge v\(version) reinstalled from Hugging Face.")
                        .font(.caption)
                    Spacer()
                    Button { updater.dismissBanner() } label: {
                        Image(systemName: "xmark").font(.caption2)
                    }
                    .buttonStyle(.plain)
                }
            case .manualInstall(_, let message):
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(Color.accentColor)
                    Text(message)
                        .font(.caption2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button { updater.dismissBanner() } label: {
                        Image(systemName: "xmark").font(.caption2)
                    }
                    .buttonStyle(.plain)
                }
            case .failed(let message):
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(message)
                            .font(.caption2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button { updater.dismissBanner() } label: {
                            Image(systemName: "xmark").font(.caption2)
                        }
                        .buttonStyle(.plain)
                    }
                    HStack(spacing: 8) {
                        Button("Retry") {
                            Task { await updater.checkForUpdates(quiet: false) }
                        }
                        .controlSize(.mini)
                        Button("Open Releases ↗") {
                            updater.openReleasesPage()
                        }
                        .controlSize(.mini)
                    }
                }
            }
        }
        .padding(8)
        .background(bannerBackground)
        .cornerRadius(8)
    }

    private var bannerBackground: Color {
        switch updater.state {
        case .failed: return Color.orange.opacity(0.12)
        case .upToDate, .forgeInstalled: return Color.green.opacity(0.12)
        default: return Color.accentColor.opacity(0.12)
        }
    }
}

private struct ModelWeightsUpdateBannerView: View {
    @ObservedObject var manager: ModelManager
    let onOpenSetup: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let overall = manager.overallDownloadSummary {
                HStack(spacing: 6) {
                    Text("Updating model weights…")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Text("\(Int((overall.progress * 100).rounded()))%")
                        .font(.caption2.monospacedDigit())
                    Button("Setup…") { onOpenSetup() }
                        .controlSize(.mini)
                }
                ProgressView(value: overall.progress)
                Text("\(ModelManager.formatBytes(overall.downloadedBytes)) / \(ModelManager.formatBytes(overall.totalBytes))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            } else if !manager.outdatedPackages.isEmpty {
                let names = manager.outdatedPackageList.map(\.name).joined(separator: ", ")
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Model weight update available")
                            .font(.caption.weight(.semibold))
                        Text("\(names) · \(ModelManager.formatBytes(manager.totalOutdatedBytes)) changed")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Update") { manager.updateAllOutdated() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                }
            }
        }
        .padding(8)
        .background(Color.orange.opacity(0.12))
        .cornerRadius(8)
    }
}

private struct PreviousCommandsView: View {
    @ObservedObject var voice: VoiceControl
    let onBack: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    onBack()
                } label: {
                    Label("Back", systemImage: "chevron.left")
                        .font(.caption)
                }
                .controlSize(.small)
                Text("Previous Commands (\(voice.recentCommands.count))")
                    .font(.headline)
                Spacer()
                Button("Open CC.log") {
                    voice.openTranscriptLog()
                }
                .controlSize(.small)
            }

            Divider()

            if voice.recentCommands.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No commands run in this session yet.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("Press \(voice.hotkeyDisplay) or click Listen / Type to issue a command. Recent commands appear here so you can inspect, edit, or retry them.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 12)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(voice.recentCommands) { rec in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(alignment: .top, spacing: 6) {
                                    Circle()
                                        .fill(rec.status == "completed" ? Color.green : (rec.status == "failed" ? Color.orange : Color.blue))
                                        .frame(width: 7, height: 7)
                                        .padding(.top, 4)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: rec.utterance)
                                            .font(.subheadline.weight(.medium))
                                            .fixedSize(horizontal: false, vertical: true)
                                        if !rec.summary.isEmpty {
                                            Text(verbatim: rec.summary)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(2)
                                        }
                                    }
                                    Spacer()
                                }
                                HStack(spacing: 6) {
                                    Spacer()
                                    Button("Edit") {
                                        onBack()
                                        voice.editCommand(rec.utterance)
                                    }
                                    .controlSize(.mini)
                                    .help("Load into Control computer box to edit before running")
                                    Button("Retry") {
                                        onBack()
                                        voice.retryTask(rec.id)
                                    }
                                    .controlSize(.mini)
                                    .buttonStyle(.borderedProminent)
                                }
                            }
                            .padding(8)
                            .background(Color.secondary.opacity(0.08))
                            .cornerRadius(6)
                        }
                    }
                }
                .frame(maxHeight: 300)
            }

            Divider()

            HStack {
                Button("Open in Command Panel") {
                    onBack()
                    voice.openRecentCommands()
                }
                .controlSize(.small)
                Spacer()
                Button("Done") { onBack() }
                    .controlSize(.small)
            }
        }
    }
}

// MARK: - About Window

@MainActor
final class AboutWindow: NSWindow {
    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 500),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        title = "About Anemll Agent Host"
        isReleasedWhenClosed = false
        level = .floating
        center()
        contentViewController = NSHostingController(rootView: AboutView(onClose: { [weak self] in
            self?.close()
        }))
    }

    func present() {
        center()
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }
}

private struct AboutView: View {
    let onClose: () -> Void

    private var appVersion: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.5.2"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? "Version \(short)" : "Version \(short) (Build \(build))"
    }

    var body: some View {
        VStack(spacing: 14) {
            VStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 64, height: 64)
                Text("Anemll Agent Host")
                    .font(.title2.weight(.semibold))
                Text(appVersion)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Local Apple Silicon Voice & Vision Desktop Agent")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 4)

            HStack(spacing: 8) {
                aboutLinkButton("anemll.com", systemImage: "globe", url: "https://www.anemll.com")
                aboutLinkButton("X · @anemll", systemImage: "at", url: "https://x.com/anemll")
                aboutLinkButton("GitHub", systemImage: "chevron.left.forwardslash.chevron.right", url: "https://github.com/Anemll/anemll_macOS_agent")
                aboutLinkButton("Models", systemImage: "cpu", url: "https://huggingface.co/anemll/anemll-agent-coreai")
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("License & Disclaimer")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Button("Acknowledgments ↗") {
                        if let url = URL(string: "https://huggingface.co/anemll/anemll-agent-coreai/blob/main/ACKNOWLEDGMENTS.md") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.link)
                    .font(.caption2)
                }

                ScrollView {
                    Text(Self.licenseNotice)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .background(Color.secondary.opacity(0.08))
                .cornerRadius(8)
                .frame(maxHeight: 215)
            }

            HStack {
                Text("© 2026 ANEMLL LLC · Apache License 2.0")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Close") { onClose() }
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.small)
            }
        }
        .padding(18)
        .frame(width: 470, height: 500)
    }

    private func aboutLinkButton(_ title: String, systemImage: String, url: String) -> some View {
        Button {
            if let dest = URL(string: url) {
                NSWorkspace.shared.open(dest)
            }
        } label: {
            Label(title, systemImage: systemImage)
                .font(.caption.weight(.medium))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private static let licenseNotice = """
    Anemll macOS Agent Host
    Copyright © 2026 ANEMLL LLC. Licensed under the Apache License, Version 2.0.

    DISCLAIMER OF WARRANTY & LIMITATION OF LIABILITY ("AS IS"):
    THIS SOFTWARE, INSTALLER, AND ALL ASSOCIATED MODEL WEIGHTS ARE PROVIDED STRICTLY "AS IS", WITHOUT WARRANTY, REPRESENTATION, GUARANTEE, OR PROMISE OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING WITHOUT LIMITATION ANY WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE, ACCURACY, SAFETY, OR NON-INFRINGEMENT.

    TO THE MAXIMUM EXTENT PERMITTED BY APPLICABLE LAW, IN NO EVENT SHALL ANEMLL LLC OR ITS CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING DATA LOSS, UNINTENDED DESKTOP ACTIONS, SYSTEM MALFUNCTION, OR COMMERCIAL LOSS) ARISING OUT OF OR IN CONNECTION WITH THE USE OF THIS SOFTWARE OR MODELS. YOU ASSUME ALL RISK AND SOLE RESPONSIBILITY FOR REVIEWING AND AUTHORIZING ALL ACTIONS.

    THIRD-PARTY MODELS & ATTRIBUTIONS:
    • OpenAI Whisper (MIT License)
    • Google Gemma 4 E2B & EmbeddingGemma 2 (Gemma Terms of Use — Gemma is provided under and subject to the Gemma Terms of Use found at ai.google.dev/gemma/terms)
    • Alibaba Qwen 35B-A3B (Apache License 2.0)
    • MacPaw Research Screen2AX-Tree dataset (Apache License 2.0) — used to train Jeff macOS control-ranking adapters
    • Google SentencePiece (Apache License 2.0)
    """
}
