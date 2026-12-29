import AppKit
import AVFoundation
import Carbon.HIToolbox
import Combine

/// User-configurable global wake-up shortcut for Voice / Command Panel.
/// Backed by Carbon `RegisterEventHotKey` (zero event tap, zero keyboard logging).
struct VoiceShortcut: Codable, Equatable, Sendable {
    let keyCode: UInt32
    let modifiers: UInt32

    static let defaultShortcut = VoiceShortcut(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(optionKey))
    static let defaultPushToTalk = VoiceShortcut(keyCode: UInt32(kVK_ANSI_Z), modifiers: UInt32(optionKey))

    static let presets: [(label: String, shortcut: VoiceShortcut)] = [
        ("⌥A (Default)", VoiceShortcut(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(optionKey))),
        ("⌥Space", VoiceShortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey))),
        ("⌃Space", VoiceShortcut(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey))),
        ("⌥⌘A", VoiceShortcut(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(optionKey | cmdKey))),
        ("⌃⌥A", VoiceShortcut(keyCode: UInt32(kVK_ANSI_A), modifiers: UInt32(controlKey | optionKey))),
        ("F5", VoiceShortcut(keyCode: UInt32(kVK_F5), modifiers: 0)),
    ]

    static let pushToTalkPresets: [(label: String, shortcut: VoiceShortcut)] = [
        ("⌥Z (Default)", VoiceShortcut(keyCode: UInt32(kVK_ANSI_Z), modifiers: UInt32(optionKey))),
        ("⌥X", VoiceShortcut(keyCode: UInt32(kVK_ANSI_X), modifiers: UInt32(optionKey))),
        ("⌃Z", VoiceShortcut(keyCode: UInt32(kVK_ANSI_Z), modifiers: UInt32(controlKey))),
        ("⌥⌘Z", VoiceShortcut(keyCode: UInt32(kVK_ANSI_Z), modifiers: UInt32(optionKey | cmdKey))),
        ("F6", VoiceShortcut(keyCode: UInt32(kVK_F6), modifiers: 0)),
    ]

    static func isFunctionKey(_ code: UInt32) -> Bool {
        let fKeys: Set<UInt32> = [
            UInt32(kVK_F1), UInt32(kVK_F2), UInt32(kVK_F3), UInt32(kVK_F4),
            UInt32(kVK_F5), UInt32(kVK_F6), UInt32(kVK_F7), UInt32(kVK_F8),
            UInt32(kVK_F9), UInt32(kVK_F10), UInt32(kVK_F11), UInt32(kVK_F12),
            UInt32(kVK_F13), UInt32(kVK_F14), UInt32(kVK_F15), UInt32(kVK_F16),
            UInt32(kVK_F17), UInt32(kVK_F18), UInt32(kVK_F19),
        ]
        return fKeys.contains(code)
    }

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.control) { mask |= UInt32(controlKey) }
        if flags.contains(.option)  { mask |= UInt32(optionKey) }
        if flags.contains(.shift)   { mask |= UInt32(shiftKey) }
        if flags.contains(.command) { mask |= UInt32(cmdKey) }
        return mask
    }

    /// Accepts any combo with ⌘, ⌥, or ⌃, or a bare Function key (F1–F19).
    /// Rejects bare letters/numbers/Esc/Return so normal typing is never hijacked.
    static func from(event: NSEvent) -> VoiceShortcut? {
        let code = UInt32(event.keyCode)
        if code == UInt32(kVK_Escape) { return nil }
        let mods = carbonModifiers(from: event.modifierFlags)
        let hasPrimaryMod = (mods & UInt32(cmdKey | optionKey | controlKey)) != 0
        guard hasPrimaryMod || isFunctionKey(code) else { return nil }
        return VoiceShortcut(keyCode: code, modifiers: mods)
    }

    var displayString: String {
        var s = ""
        if (modifiers & UInt32(controlKey)) != 0 { s += "⌃" }
        if (modifiers & UInt32(optionKey))  != 0 { s += "⌥" }
        if (modifiers & UInt32(shiftKey))   != 0 { s += "⇧" }
        if (modifiers & UInt32(cmdKey))     != 0 { s += "⌘" }
        s += Self.keyName(for: keyCode)
        return s
    }

    static func keyName(for code: UInt32) -> String {
        switch Int(code) {
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_ANSI_Grave: return "`"
        case kVK_ANSI_Minus: return "-"
        case kVK_ANSI_Equal: return "="
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Backslash: return "\\"
        case kVK_ANSI_Semicolon: return ";"
        case kVK_ANSI_Quote: return "'"
        case kVK_ANSI_Comma: return ","
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Slash: return "/"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        case kVK_F13: return "F13"
        case kVK_F14: return "F14"
        case kVK_F15: return "F15"
        case kVK_F16: return "F16"
        case kVK_F17: return "F17"
        case kVK_F18: return "F18"
        case kVK_F19: return "F19"
        default: return "Key\(code)"
        }
    }
}

// Register a single configurable Carbon hotkey. Supports both press (toggle)
// and hold-and-release (Push-to-Command). Zero event tap or keyboard logging.
@MainActor
final class VoiceHotKey {
    private var registration: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var down = false
    private let hotKeyID: UInt32
    private let onPress: () -> Void
    private let onRelease: (() -> Void)?

    init(hotKeyID: UInt32 = 1, toggle: @escaping () -> Void, onRelease: (() -> Void)? = nil) {
        self.hotKeyID = hotKeyID
        self.onPress = toggle
        self.onRelease = onRelease
    }

    func register(_ shortcut: VoiceShortcut = .defaultShortcut) throws {
        unregister()
        let target = GetApplicationEventTarget()
        var events = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                      EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let status = InstallEventHandler(target, { _, event, context in
            var key = EventHotKeyID()
            guard let event, let context, GetEventParameter(event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),nil,MemoryLayout<EventHotKeyID>.size,nil,&key) == noErr,
                key.signature == 0x414E4343 else { return OSStatus(eventNotHandledErr) }
            let shortcut = Unmanaged<VoiceHotKey>.fromOpaque(context).takeUnretainedValue()
            guard key.id == shortcut.hotKeyID else { return OSStatus(eventNotHandledErr) }
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            DispatchQueue.main.async { shortcut.changed(pressed) }
            return noErr
        }, 2, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr, RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers,
                EventHotKeyID(signature:0x414E4343,id:hotKeyID),target,0,&registration) == noErr else {
            unregister()
            throw VoiceFailure("\(shortcut.displayString) is unavailable. Choose another shortcut or release the conflicting app shortcut.")
        }
    }

    private func changed(_ pressed: Bool) {
        guard registration != nil, down != pressed else { return }
        down = pressed
        if pressed { onPress() }
        else { onRelease?() }
    }

    func unregister() {
        if let registration { UnregisterEventHotKey(registration) }
        if let handler { RemoveEventHandler(handler) }
        registration = nil
        handler = nil
        down = false
    }
}

@MainActor
final class VoiceControl: ObservableObject {
    enum Phase: Equatable {
        case idle, requesting, listening, finishing, interpreting
    }
    enum Outcome { case ready, success, error }
    struct TabChoice: Identifiable {
        let id = UUID()
        let title: String
        let undo: Bool
        fileprivate let perform: @MainActor () async throws -> String
    }
    @Published private(set) var tabChoice: TabChoice?
    private(set) var clearSpokenTurn = false
    var awaitingTabAnswer: (() -> Bool)?
    private var matchingTabReadings = false
    private var confirmedApp: DesktopDirectory.AppEntry?
    private var offerApp: DesktopDirectory.AppEntry?
    private(set) var checkedTabAnswer = false
    @Published private(set) var feedbackID: UInt64?
    enum AutoScrollSpeed: Int, CaseIterable {
        case slow = 0
        case medium = 1
        case fast = 2

        var title: String {
            switch self {
            case .slow: return "Slow"
            case .medium: return "Medium"
            case .fast: return "Fast"
            }
        }

        /// Smooth continuous pixel delta per ~33 ms tick (~30 Hz):
        /// slow ≈ 60 px/s, medium ≈ 120 px/s, fast ≈ 240 px/s.
        var pixelsPerTick: Int32 {
            switch self {
            case .slow: return 2
            case .medium: return 4
            case .fast: return 8
            }
        }

        static func from(_ name: String) -> AutoScrollSpeed {
            switch name.lowercased() {
            case "slow", "slower", "slowly": return .slow
            case "fast", "faster", "quickly": return .fast
            default: return .medium
            }
        }
    }

    private var pending: PendingQuestion?
    var awaitingAnswer: Bool { pending != nil }
    var pendingOptionCount: Int { pending?.options.count ?? 0 }
    @Published private(set) var listeningForPendingAnswer = false
    @Published private(set) var isAutoScrolling = false
    @Published private(set) var autoScrollListening = false
    private(set) var autoScrollDirection = "down"
    private(set) var autoScrollSpeed: AutoScrollSpeed = .medium
    private var autoScrollTask: Task<Void, Never>?
    private var autoScrollKeyMonitor: Any?
    private var autoScrollTargetPID: pid_t?
    private var autoScrollTargetApp = ""
    var autoScrollPrepare: (@MainActor (CGRect?) -> Void)?
    var autoScrollTick: (@MainActor (Int32) -> Bool)?
    private var lastTurnWasPushToTalk = false
    @Published private(set) var previewOnly = false
    @Published private(set) var guidedMode = UserDefaults.standard.bool(forKey: "cc.guidedMode")
    @Published private(set) var autoCollapseHUD: Bool = (UserDefaults.standard.object(forKey: "cc.autoCollapseHUD") as? Bool) ?? true
    @Published var hudCollapsed = false
    @Published var expandRecentHistory = false
    @Published private(set) var focusInputRequest: UInt64 = 0
    private var clearTurn = false
    private struct PlanRemainder {
        let question: UUID
        let steps: [VoicePlan.Step]
        let owner: String
        let pid: pid_t
        let sameWindow: (@MainActor () -> Bool)?
    }
    private var remainder: PlanRemainder?
    private var completedAction = false
    private var nativeDispatchStarted = false
    func didPerformAction() { completedAction = true }
    private var inverseTab: (choice: TabChoice, until: ContinuousClock.Instant)?
    var menuFocus: (@MainActor (pid_t) -> (@MainActor () -> Bool)?)?

    func setPreviewOnly(_ enabled: Bool) {
        guard phase == .idle || (phase == .listening && transcript.isEmpty), enabled != previewOnly else { return }
        forgetQuestion()
        clearTabChoice()
        inverseTab = nil
        clearContext?()
        hideReply?()
        previewOnly = enabled
        status = enabled ? "Preview · Desktop actions off" : "Desktop actions enabled"
        CCTrace.event("preview.mode",["enabled":enabled ? 1:0])
    }

    func setGuidedMode(_ enabled: Bool) {
        guidedMode = enabled
        UserDefaults.standard.set(enabled, forKey: "cc.guidedMode")
        CCTrace.event("voice.guided_mode", ["enabled": enabled ? 1 : 0])
        status = enabled ? "Guided Mode ON · Confirming every step" : "Guided Mode OFF"
    }

    func setAutoCollapseHUD(_ enabled: Bool) {
        autoCollapseHUD = enabled
        UserDefaults.standard.set(enabled, forKey: "cc.autoCollapseHUD")
        if !enabled && hudCollapsed {
            hudCollapsed = false
        }
        CCTrace.event("voice.hud_auto_collapse", ["enabled": enabled ? 1 : 0])
    }

    func setHUDCollapsed(_ collapsed: Bool) {
        guard hudCollapsed != collapsed else { return }
        hudCollapsed = collapsed
        CCTrace.event("voice.hud_collapse", ["collapsed": collapsed ? 1 : 0])
    }

    func requestInputFocus() {
        focusInputRequest &+= 1
    }

    func preview(_ action: String) -> String {
        let result = "Preview · Would " + action
        CCTrace.event("action.preview")
        logText("preview.intent",result)
        return result
    }
    private var questionTimer: Task<Void,Never>?
    private var feedbackTimer: Task<Void,Never>?
    private var turnStarted = ContinuousClock.now
    @Published private(set) var outcome: Outcome = .ready
    @Published private(set) var meter = 0.0
    @Published private(set) var phase: Phase = .idle
    var showPanel: (() -> Void)?
    var showPanelPassive: (() -> Void)?
    var showPanelCollapsed: (() -> Void)?
    var isPanelVisible: (() -> Bool)?
    var closePanel: (() -> Void)?
    var collapseHUDOnMute: (() -> Void)?
    var openSettingsPopover: (() -> Void)?
    var releasePanelFocus: (() -> Void)?
    enum ReplyPhase: Equatable, Sendable {
        case listening
        case processing
        case reply
        case confirmation
        case autoScroll
    }

    struct ReplyPresentation: Equatable, Sendable {
        let text: String
        let phase: ReplyPhase
        let turnID: UUID
    }

    var showReply: ((String) -> Void)?
    var presentReply: ((ReplyPresentation) -> Void)?
    var hideReply: (() -> Void)?
    private(set) var replyTurnID = UUID()
    private var lastDisplayedPartial: String?

    private func emitReply(_ text: String, phase: ReplyPhase, turnID: UUID? = nil) {
        let id = turnID ?? replyTurnID
        if let presentReply {
            presentReply(ReplyPresentation(text: text, phase: phase, turnID: id))
        } else {
            showReply?(text)
        }
    }
    var tabLookup: (@MainActor (TabQuery,String) async throws -> String)?
    var tabTurn: (@MainActor (String) async throws -> String?)?
    var browserCorrection: (@MainActor (String) -> BrowserInput?)?
    var textEntryTurn: (@MainActor (String,Bool) async throws -> String?)?
    var browserTurn: (@MainActor (BrowserInput,Bool) async throws -> String)?
    var pageTurn: (@MainActor (String,Bool) async throws -> String?)?
    var contextualRead: (@MainActor (String) async throws -> String?)?
    var speechContext: (@MainActor () async -> SpeechScene)?
    var windowHints: (@MainActor () -> [String])?
    var visibleAppNames: (@MainActor () -> [String])?
    var screenLabels: (@MainActor () async -> ScreenLabels?)?
    var desktopDirectory: (@MainActor () async -> DesktopDirectory.Snapshot)?
    var executeMenu: (@MainActor (pid_t, DesktopDirectory.MenuEntry, String) async throws -> String)?
    var worldResolve: (@MainActor (String, Bool) async -> String?)?
    var observeDesktop: (@MainActor (Bool) -> Void)?
    var partialPrepare: (@MainActor (String) async -> Void)?
    var clearContext: (() -> Void)?
    let agentLoop = VoiceAgentLoop()
    var agentToolRuntime: (@MainActor () -> AgentToolRuntime)?
    @Published var useAgenticLoop = true
    @Published private(set) var recentCommands: [VoiceAgentLoop.TaskRecord] = []
    var planSettleDelay: Duration = .milliseconds(250)

    func setAgentProgress(_ label: String) {
        guard !label.isEmpty else { return }
        status = label
    }

    func setQwenActivity(_ kind: String?) {
        qwenActiveKind = kind
    }
    @Published private(set) var status = "Press ⌥A to speak or choose Type. Say “mute” to stop listening."
    @Published private(set) var transcript = ""
    @Published var logTranscripts = CommandLine.arguments.contains("--cc-transcripts")
    var showRunButton: Bool { phase == .idle && !transcript.isEmpty }
    func logText(_ event: StaticString, _ text: String) {
        if logTranscripts { CCTrace.transcript(event,turn:generation,text:text) }
    }
    @Published private(set) var stablePartial = ""
    @Published private(set) var shortcutEnabled = false
    @Published private(set) var hotkey: VoiceShortcut = .defaultShortcut
    var hotkeyDisplay: String { hotkey.displayString }
    @Published private(set) var pushToTalkEnabled = false
    @Published private(set) var pushToTalkHotkey: VoiceShortcut = .defaultPushToTalk
    var pushToTalkDisplay: String { pushToTalkHotkey.displayString }
    @Published private(set) var pushToTalkHolding = false
    @Published private(set) var pushToTalkBackground = false
    private var pushToTalkOneShot = false
    private var pushToTalkReleasedEarly = false
    @Published private(set) var useGemmaSpeech: Bool
    @Published private(set) var useDesktopHints: Bool
    @Published private(set) var useNativeIndex: Bool
    @Published private(set) var qwenStatus: String?
    @Published private(set) var qwenActiveKind: String?
    private(set) var userDisabledPlanner = false
    var qwenCalling: Bool { qwenActiveKind != nil }
    @Published private(set) var qwenServer: QwenAdvisor.Server = .m5
    @Published private(set) var qwenAvailability: QwenAdvisor.Availability = .checking
    @Published private(set) var showQwenStrip = true
    @Published private(set) var customAPIConfig: QwenAdvisor.CustomConfig = CustomAPIStore.current
    @Published private(set) var hasCustomAPIKey: Bool = CustomAPIStore.hasAPIKey
    var openCustomAPISettings: (() -> Void)?
    var openModelManager: (() -> Void)?
    var openAbout: (() -> Void)?
    private var monitor: Task<Void,Never>?
    private var healthRevision = 0
    #if COMMAND_PANEL_TESTS
    var testProbe: (@MainActor (QwenAdvisor.Server) async -> QwenAdvisor.Availability)?
    #endif
    var qwenTest: Bool { qwenStatus != nil }
    var onDevicePlannerLabel: String {
        VoiceModelPaths.isBalancedJeffV4Installed()
            ? "On-Device · Gemma E2B + Jeff V4"
            : "On-Device · Gemma E2B"
    }
    func serverMenuLabel(_ server: QwenAdvisor.Server) -> String {
        switch server {
        case .m5:
            if let detected = QwenAdvisor.LocalForgeModelCache.shortName {
                return "Local · ANEMLL Forge (\(detected))"
            }
            return "Local · ANEMLL Forge (:8081)"
        case .custom:
            if customAPIConfig.isConfigured {
                return "Remote · \(customAPIConfig.displayHost) (\(customAPIConfig.shortModelName))"
            }
            return "Remote · Custom URL…"
        default:
            return server.title
        }
    }
    var qwenTitle: String {
        if qwenServer == .custom {
            return customAPIConfig.isConfigured ? ("Remote · " + customAPIConfig.shortModelName) : "Remote · Custom URL"
        }
        if qwenServer == .m5 {
            if let detected = QwenAdvisor.LocalForgeModelCache.shortName {
                return "Local Forge · " + detected
            }
            return "Local Forge"
        }
        return "Forge · " + qwenServer.shortName
    }
    var activeServerStatusTitle: String {
        if qwenServer == .custom {
            guard customAPIConfig.isConfigured else { return "Remote · Custom URL" }
            return "Remote (\(customAPIConfig.displayHost)) · \(customAPIConfig.shortModelName)"
        }
        return qwenTitle
    }
    var canChangeServer: Bool { (phase == .idle || phase == .listening) && transcript.isEmpty }
    let qwen = QwenSession()
    private typealias Opinion = Task<QwenSession.Result?,Never>
    private let jeff: JeffShadow?
    private var opinion: Opinion?
    private var opinionID = UUID()
    @Published private(set) var vocabulary: [String]
    var hasGemmaSpeech: Bool { speechWorker != nil }
    var hasNativeIndex: Bool { labelWorker != nil }
    @Published private(set) var folder: URL
    @Published private(set) var microphone = AVCaptureDevice.authorizationStatus(for:.audio)
    var hasWhisper: Bool { whisper != nil }

    private let model: GemmaClassifier
    private var whisper: SpeechTranscribing?
    private let speechWorker: SpeechComparing?
    private var labelWorker: LabelIndexing?
    private var indexing: Task<Void,Never>?
    private var prepared = Set<Int>()
    private var lastTypingWarm: ContinuousClock.Instant?
    private let preferences: UserDefaults
    private var scene = SpeechScene()
    private var hintRead: Task<Void,Never>?
    private var alternatives = [String]()
    private struct Comparison {
        let audio: VoiceEndpoint
        let clip: SpeechClip
        let candidates: [String]
        let task: Task<SpeechReading,Error>
    }
    private var comparison: Comparison?
    private let execute: @MainActor (VoiceCommand, PiVoiceTarget?) async throws -> String
    private lazy var shortcut = VoiceHotKey(hotKeyID: 1, toggle: { [weak self] in self?.toggle(fromShortcut: true) })
    private lazy var pushToTalk = VoiceHotKey(
        hotKeyID: 2,
        toggle: { [weak self] in self?.pushToTalkDown() },
        onRelease: { [weak self] in self?.pushToTalkUp() }
    )
    private var panelOpen = false {
        didSet { if oldValue != panelOpen { monitorQwen() } }
    }
    private var popoverOpen = false {
        didSet { if oldValue != popoverOpen { monitorQwen() } }
    }

    func setPopoverOpen(_ open: Bool) {
        popoverOpen = open
    }
    // A session survives the short recognition tasks used for individual commands.
    // Only explicit microphone activation starts one. Typed submissions stay muted.
    private(set) var voiceSession = false
    #if COMMAND_PANEL_TESTS
    private var simulateSpeech = false
    #endif
    private var engine: AVAudioEngine?
    private var bargeInEngine: AVAudioEngine?
    private var bargeInLevel = VoiceLevel(collectAudio: true, maxSeconds: 6)
    private var bargeInTimer: Task<Void,Never>?
    private var bargeInDecoding: Task<Void,Never>?
    private var lastBargeInVoiced = 0.0
    private var lastWhisperHints = [String]()
    private var whisperInput = false
    private var decoding: Task<Void,Never>?
    private var captured: VoiceEndpoint?
    private var reading: WhisperReading?
    private var bestReadingInUtterance: WhisperReading?
    private var bestPartialInUtterance: WhisperReading?
    private var verified = false
    private var draftInProgress = false
    private var partialDecoding: Task<Void,Never>?
    private var partialPreparing: Task<Void,Never>?
    private var lastPartialVoiced = 0.0
    private var lastPartialElapsed = 0.0
    private var previousPartialWords = [Substring]()
    private var preparedPartial = ""
    private static let partialMinVoiced = 0.45
    private static let partialStepVoiced = 0.40
    private static let partialStepElapsed = 0.40
    private var operation: Task<Void,Never>?
    private var endTimer: Task<Void,Never>?
    private var deadline: Task<Void,Never>?
    private var generation = UUID()
    private var ending: VoiceEndpoint.Ending?
    private var checkedLaunch: (name: String, installed: Bool)?
    private var lastRevision = ContinuousClock.now
    private var level = VoiceLevel()
    private var lastRollCount = 0
    private var prefixAtPause: String?
    private var wordGap: Double?
    private var piTarget: PiVoiceTarget?
    private let currentEditor: @MainActor () -> PiVoiceTarget?
    private var recent: [QuestionTurn] = []
    private var forgetQuestions: Task<Void,Never>?
    private var warmupCancellable: AnyCancellable?
    private static let folderKey = "cc.gemmaFolder"
    private static let shortcutKey = "cc.hotkey"
    private static let shortcutCodeKey = "cc.hotkeyCode"
    private static let shortcutModifiersKey = "cc.hotkeyModifiers"
    private static let pushToTalkKey = "cc.pushToTalkEnabled"
    private static let pushToTalkCodeKey = "cc.pushToTalkCode"
    private static let pushToTalkModifiersKey = "cc.pushToTalkModifiers"
    private static let speechKey = "cc.gemmaSpeech"
    private static let hintsKey = "cc.desktopHints"
    private static let indexKey = "cc.nativeLabelIndex"
    private static let vocabularyKey = "cc.speechVocabulary"

    nonisolated private static func defaultWhisper() -> SpeechTranscribing? {
        #if canImport(CoreAI) && !COMMAND_PANEL_TESTS
        if #available(macOS 27, *), let native = InProcessWhisper.shared {
            return native
        }
        #endif
        return SpeechWorker.Runtime.whisper().map(SpeechWorker.init)
    }

    private var localGemmaThinkingStatus: String {
        #if canImport(CoreAI) && !COMMAND_PANEL_TESTS
        if #available(macOS 27, *), let gemma = InProcessGemmaVision.shared, !gemma.isLoaded {
            return CoreAIHardware.isAppleM1Family
                ? "Compiling / loading Gemma E2B cache on Apple M1 (first run ~2 min — please wait)…"
                : "Compiling / loading Gemma E2B cache (first run ~1 min)…"
        }
        #endif
        return "Gemma is thinking locally…"
    }

    nonisolated private static func defaultLabelWorker() -> LabelIndexing? {
        #if canImport(CoreAI) && !COMMAND_PANEL_TESTS
        if #available(macOS 27, *), let native = InProcessLabels.shared {
            return native
        }
        #endif
        return SpeechWorker.Runtime.nativeIndex().map(SpeechWorker.init)
    }

    init(model: GemmaClassifier = GemmaClassifier(),
         jeff: JeffShadow? = JeffShadow.enabled ? JeffShadow() : nil,
         whisper: SpeechTranscribing? = VoiceControl.defaultWhisper(),
         speechWorker: SpeechComparing? = nil,
         labelWorker: LabelIndexing? = VoiceControl.defaultLabelWorker(),
         preferences: UserDefaults = .standard,
         currentEditor: @escaping @MainActor () -> PiVoiceTarget? = PiVoiceTarget.current,
         execute: @escaping @MainActor (VoiceCommand, PiVoiceTarget?) async throws -> String = VoiceActions.execute) {
        self.model = model
        self.jeff = jeff
        self.whisper = whisper
        self.speechWorker = speechWorker
        self.labelWorker = labelWorker
        self.preferences = preferences
        useNativeIndex = labelWorker != nil && (preferences.object(forKey:Self.indexKey) as? Bool ?? true)
        useGemmaSpeech = speechWorker != nil && (preferences.object(forKey:Self.speechKey) as? Bool ?? true)
        useDesktopHints = preferences.object(forKey:Self.hintsKey) as? Bool ?? true
        vocabulary = preferences.stringArray(forKey:Self.vocabularyKey) ?? []
        if preferences.object(forKey: Self.shortcutCodeKey) != nil {
            let code = UInt32(max(0, preferences.integer(forKey: Self.shortcutCodeKey)))
            let mods = UInt32(max(0, preferences.integer(forKey: Self.shortcutModifiersKey)))
            let saved = VoiceShortcut(keyCode: code, modifiers: mods)
            hotkey = saved
            status = "Press \(saved.displayString) to speak or choose Type. Say “mute” to stop listening."
        }
        if preferences.object(forKey: Self.pushToTalkCodeKey) != nil {
            let code = UInt32(max(0, preferences.integer(forKey: Self.pushToTalkCodeKey)))
            let mods = UInt32(max(0, preferences.integer(forKey: Self.pushToTalkModifiersKey)))
            pushToTalkHotkey = VoiceShortcut(keyCode: code, modifiers: mods)
        }
        self.currentEditor = currentEditor
        self.execute = execute
        if let saved = preferences.url(forKey:Self.folderKey), GemmaClassifier.hasWeights(saved) {
            folder = saved
        } else { folder = GemmaClassifier.defaultFolder }
        agentLoop.onTasksChanged = { [weak self] recent in
            self?.recentCommands = recent
        }
        warmupCancellable = CoreAIWarmupMonitor.shared.$activeModel
            .receive(on: RunLoop.main)
            .sink { [weak self] active in
                guard let self else { return }
                if active == nil, self.status.hasPrefix("Compiling / loading Gemma") {
                    self.status = "Gemma is thinking locally…"
                }
            }
    }

    /// Re-probes on-disk Core AI models after the Setup Wizard finishes downloading them,
    /// so Whisper, EmbeddingGemma 2, and Gemma 4 E2B Vision activate immediately without restart.
    func reloadLocalModels() {
        var changed = false
        if whisper == nil, let freshWhisper = VoiceControl.defaultWhisper() {
            whisper = freshWhisper
            changed = true
        }
        if labelWorker == nil, let freshLabels = VoiceControl.defaultLabelWorker() {
            labelWorker = freshLabels
            useNativeIndex = preferences.object(forKey: Self.indexKey) as? Bool ?? true
            changed = true
        }
        if changed {
            objectWillChange.send()
        }
        refresh()
    }

    /// Retry a recorded task from its last verified step with a fresh screen observation.
    func retryTask(_ taskID: String) {
        let qwenOnline = qwenTest && qwenAvailability != .offline && qwenAvailability != .missingModel
        let localReady = agentLoop.hasLocalPlanner
        guard phase == .idle || phase == .listening,
              let record = agentLoop.task(id: taskID),
              let makeRuntime = agentToolRuntime,
              useAgenticLoop, qwenOnline || localReady else { return }
        forgetQuestion()
        clearTabChoice()
        stopOpinion()
        qwen.reset()
        releaseSpeech()
        let id = UUID()
        generation = id
        turnStarted = .now
        transcript = record.utterance
        phase = .interpreting
        outcome = .ready
        status = qwenOnline ? "Retrying…" : "Retrying locally with Gemma…"
        if qwenTest { qwenStatus = qwenOnline ? (previewOnly ? "Agentic · retry preview…" : "Agentic · \(qwenServer.shortName)…") : "Local · Gemma E2B…" }
        CCTrace.event("turn.retry", ["chars": record.utterance.count, "qwen": qwenOnline ? qwenServer.number : 0], turn: id)
        operation = CCTrace.$turn.withValue(id) { Task {
            do {
                try Task.checkCancellation()
                guard generation == id else { return }
                let runtime = makeRuntime()
                var activeServer = qwenServer
                var usedLocal = !qwenOnline
                var result = try await agentLoop.run(
                    record.utterance, server: activeServer, runtime: runtime,
                    previewOnly: previewOnly, uncertainSpeech: false, retryTaskID: taskID,
                    useLocalGemma: usedLocal, guidedMode: guidedMode
                )
                try Task.checkCancellation()
                guard generation == id else { return }
                if result == .unavailable && !usedLocal {
                    let backup = activeServer.fallbackServer
                    var retry: VoiceAgentLoop.Outcome = .unavailable
                    if backup != activeServer {
                        CCTrace.event("agent.failover", ["from": activeServer.number, "to": backup.number])
                        retry = try await agentLoop.run(
                            record.utterance, server: backup, runtime: runtime,
                            previewOnly: previewOnly, uncertainSpeech: false, retryTaskID: taskID,
                            useLocalGemma: false, guidedMode: guidedMode
                        )
                        try Task.checkCancellation()
                        guard generation == id else { return }
                    }
                    if retry != .unavailable {
                        activeServer = backup
                        result = retry
                    } else if localReady {
                        CCTrace.event("agent.fallback_gemma", ["from": backup.number])
                        usedLocal = true
                        status = "Retrying locally with Gemma…"
                        result = try await agentLoop.run(
                            record.utterance, server: activeServer, runtime: runtime,
                            previewOnly: previewOnly, uncertainSpeech: false, retryTaskID: taskID,
                            useLocalGemma: true, guidedMode: guidedMode
                        )
                    }
                }
                switch result {
                case .replied(let reply):
                    if qwenTest { qwenStatus = usedLocal ? "Local · Gemma E2B" : "Agentic · \(activeServer.shortName)" }
                    releasePanelFocus?()
                    complete(reply, status: reply)
                case .pausedForConfirmation(let prompt):
                    if qwenTest { qwenStatus = usedLocal ? "Local · confirm" : "Agentic · confirm" }
                    complete(prompt, status: prompt)
                case .ignored:
                    if qwenTest { qwenStatus = usedLocal ? "Local · ignored" : "Agentic · ignored" }
                    finishIgnored()
                case .unavailable:
                    if qwenTest { qwenStatus = "Agentic · unavailable" }
                    commandFailed("Planner unavailable. Try again.")
                }
            } catch is CancellationError {
                return
            } catch {
                guard generation == id else { return }
                commandFailed(error.localizedDescription)
            }
        } }
    }

    func setGemmaSpeech(_ enabled: Bool) {
        guard phase == .idle, hasGemmaSpeech else { return }
        useGemmaSpeech = enabled
        preferences.set(enabled,forKey:Self.speechKey)
        if enabled { speechWorker?.warm() } else { speechWorker?.unload() }
    }

    func setDesktopHints(_ enabled: Bool) {
        guard phase == .idle else { return }
        forgetQuestion()
        stopOpinion()
        qwen.reset()
        useDesktopHints = enabled
        observeDesktop?(panelOpen && enabled)
        preferences.set(enabled,forKey:Self.hintsKey)
        updateIndex()
    }

    func setNativeIndex(_ enabled: Bool) {
        guard phase == .idle, labelWorker != nil else { return }
        forgetQuestion()
        useNativeIndex = enabled
        preferences.set(enabled,forKey:Self.indexKey)
        updateIndex()
    }

    // Prime the model without reading any UI. Only an explicitly opened
    // panel can start a single, bounded AX read per turn. The background
    // cache holds vectors, never target handles or permission to act.
    private func updateIndex() {
        indexing?.cancel()
        indexing = nil
        prepared.removeAll()
        guard let labelWorker else { return }
        guard useNativeIndex, useDesktopHints else { labelWorker.unload(); return }
        labelWorker.warm()
        guard panelOpen, let screenLabels else { return }
        indexing = Task(priority:.utility) { [weak self] in
            do {
                try await Task.sleep(for:.milliseconds(180))
                guard let source = await screenLabels(), !source.labels.isEmpty else { return }
                try Task.checkCancellation()
                try await labelWorker.prepare(source.labels)
                try Task.checkCancellation()
                self?.prepared = Set(source.labels.map(\.hashValue))
            } catch {
                // Speculative work may be cancelled or unavailable. A real
                // lookup always obtains a fresh snapshot and checks readiness.
            }
        }
    }

    // Only reorder names from the fresh filtered AX snapshot. A cache hit
    // improves speed, never access. A label absent from this turn cannot be
    // resurrected by a score or a previous process.
    func relevantControls(_ source: [String], for text: String, limit: Int) async -> [String] {
        let valid = ScreenLabels(source.compactMap(QwenPrivacy.name)).labels
        let baseline = QwenScene.shortlist(valid,for:text,limit:limit)
        guard valid.count > limit, limit > 0, useNativeIndex, useDesktopHints,
              let labelWorker, labelWorker.isReady, !prepared.isEmpty, ScreenLabels.accepts(text) else {
            return baseline
        }
        let available = ScreenLabels(valid.filter { prepared.contains($0.hashValue) })
        guard !available.labels.isEmpty,
              let reading = try? await labelWorker.match(text,labels:available.labels,clip:nil),
              !Task.isCancelled else { return baseline }
        let semantic = available.shortlist(reading)
        var included = Set(semantic.prefix(min(3,limit)))
        for label in baseline where included.count < limit { included.insert(label) }
        return valid.filter { included.contains($0) }
    }

    // Deliberately session-only. Never enable remote processing for text
    // already being composed or for a microphone that is already open.
    func setQwenTest(_ enabled: Bool, userInitiated: Bool = true) {
        if userInitiated { userDisabledPlanner = !enabled }
        guard enabled != qwenTest else {
            if userInitiated { persistPlannerSelection() }
            return
        }
        if enabled {
            guard phase == .idle, transcript.isEmpty else { return }
            showQwenStrip = true
            qwenStatus = "Ready"
        } else {
            if phase != .idle { cancel() }
            stopOpinion()
            qwen.reset()
            qwenStatus = nil
        }
        if userInitiated { persistPlannerSelection() }
        CCTrace.event("qwen.mode",["enabled":enabled ? 1:0,"server":qwenServer.number])
        monitorQwen()
    }

    private func persistPlannerSelection() {
        #if !COMMAND_PANEL_TESTS
        if !qwenTest {
            ModelManager.shared.plannerMode = .coreAIOnly
        } else if qwenServer == .custom {
            ModelManager.shared.plannerMode = .customAPI
        } else if qwenServer == .m5 {
            ModelManager.shared.plannerMode = .externalForge
        }
        #endif
    }

    /// Connects immediately to local ANEMLL Forge (`127.0.0.1:8081`), cleanly pausing
    /// an idle listening session if needed so a user click always succeeds.
    func connectLocalForge() {
        userDisabledPlanner = false
        if phase == .listening && transcript.isEmpty {
            cancel()
        }
        guard phase == .idle, transcript.isEmpty else { return }
        selectQwenServer(.m5)
        setQwenTest(true, userInitiated: true)
    }

    func selectQwenServer(_ server: QwenAdvisor.Server, persist: Bool = false) {
        guard canChangeServer else { return }
        if server != qwenServer {
            stopOpinion()
            qwen.reset()
            qwenServer = server
            if qwenTest { qwenStatus = "Ready" }
            CCTrace.event("qwen.server",["server":server.number])
            monitorQwen()
            if server == .custom && !customAPIConfig.isConfigured {
                openCustomAPISettings?()
            }
        }
        if persist { persistPlannerSelection() }
    }

    /// Selects a planner server AND ensures Planner (LLM) mode is enabled so a single
    /// menu click switches directly from On-Device Gemma or another server, and persists
    /// the selection across app restarts and software updates.
    func activatePlannerServer(_ server: QwenAdvisor.Server) {
        guard canChangeServer else { return }
        if !qwenTest && phase == .listening && transcript.isEmpty {
            cancel()
        }
        selectQwenServer(server, persist: false)
        if !qwenTest {
            setQwenTest(true, userInitiated: true)
        } else {
            persistPlannerSelection()
        }
    }

    /// Saves a custom OpenAI-compatible URL API configuration (Keychain-backed optional API key).
    /// Returns an error message on invalid URL/model, or nil on success.
    @discardableResult
    func configureCustomAPI(
        baseURL: String,
        model: String,
        apiKey: String? = nil,
        keepExistingKey: Bool = true,
        useForVision: Bool = true,
        activate: Bool = true
    ) -> String? {
        let candidate = QwenAdvisor.CustomConfig(
            baseURL: baseURL,
            model: model,
            useForVision: useForVision
        ).sanitized()
        guard candidate.chatCompletionsURL != nil else {
            return "Enter a valid http:// or https:// API base URL."
        }
        guard !candidate.model.isEmpty else {
            return "Enter a model ID (for example gpt-4.1-mini or gemini-2.5-flash)."
        }
        CustomAPIStore.update(candidate)
        if let apiKey {
            let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                CustomAPIStore.setAPIKey(trimmed)
            } else if !keepExistingKey {
                CustomAPIStore.setAPIKey(nil)
            }
        } else if !keepExistingKey {
            CustomAPIStore.setAPIKey(nil)
        }
        customAPIConfig = CustomAPIStore.current
        hasCustomAPIKey = CustomAPIStore.hasAPIKey
        stopOpinion()
        qwen.reset()
        if activate {
            qwenServer = .custom
            showQwenStrip = true
            if qwenStatus == nil { qwenStatus = "Ready" }
            CCTrace.event("qwen.server", ["server": QwenAdvisor.Server.custom.number])
            monitorQwen()
        } else if qwenServer == .custom {
            monitorQwen()
        }
        return nil
    }

    func clearCustomAPIKey() {
        CustomAPIStore.setAPIKey(nil)
        hasCustomAPIKey = CustomAPIStore.hasAPIKey
        if qwenServer == .custom { monitorQwen() }
    }

    func testCustomAPI(baseURL: String, model: String, apiKey: String?, keepExistingKey: Bool) async -> QwenAdvisor.Availability {
        let candidate = QwenAdvisor.CustomConfig(baseURL: baseURL, model: model, useForVision: true).sanitized()
        guard candidate.isConfigured else { return .notConfigured }
        let trimmed = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let key: String? = !trimmed.isEmpty ? trimmed : (keepExistingKey ? CustomAPIStore.apiKey() : nil)
        return await QwenAdvisor.Connection.checkCustom(config: candidate, apiKey: key)
    }

    // Keep reachability separate from the last command. A local result,
    // a dismissed turn or a stale probe must not mask a lost connection.
    private func updateAvailability(_ state: QwenAdvisor.Availability) {
        healthRevision += 1
        let old = qwenAvailability
        guard old != state else { return }
        qwenAvailability = state
        let event: StaticString
        switch state {
        case .online:
            event = old.unavailable ? "qwen.reconnected" : "qwen.online"
            if old.unavailable { qwenStatus = "Reconnected" }
        case .offline: event = "qwen.offline"
        case .timeout: event = "qwen.timeout"
        case .missingModel: event = "qwen.model_missing"
        case .unauthorized: event = "qwen.unauthorized"
        case .notConfigured: event = "qwen.not_configured"
        case .checking: return
        }
        CCTrace.event(event,["server":qwenServer.number])
    }

    private func monitorQwen() {
        monitor?.cancel()
        monitor = nil
        let visible = panelOpen || popoverOpen
        if !visible { return }
        if qwenAvailability != .online { updateAvailability(.checking) }
        guard qwenTest else { return }
        #if COMMAND_PANEL_TESTS
        guard let probe = testProbe else { return }  // offline tests never contact a server
        #else
        let probe = QwenAdvisor.Availability.check
        #endif
        let server = qwenServer
        monitor = Task { [weak self] in
            while !Task.isCancelled, let revision = self?.healthRevision {
                let result = await probe(server)
                guard !Task.isCancelled, let self, self.qwenTest, (self.panelOpen || self.popoverOpen), self.qwenServer == server else { return }
                if revision == self.healthRevision { self.updateAvailability(result) }
                do { try await Task.sleep(for:.seconds(self.qwenAvailability.unavailable ? 5 : 15)) }
                catch { return }
            }
        }
    }

    func setVocabulary(_ text: String) {
        guard phase == .idle else { return }
        vocabulary = SpeechScene.vocabulary(text)
        preferences.set(vocabulary,forKey:Self.vocabularyKey)
    }

    func start() {
        CCTrace.event("host.start",["world_model":1,"build":Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0,
            "pid":Int(getpid()),"whisper":hasWhisper ? 1:0,"jeff_shadow":jeff == nil ? 0:1,
            "jeff_version":jeff == nil ? 0:JeffShadow.profile.rawValue,"jeff_port":jeff == nil ? 0:JeffShadow.profile.port,
            "qwen":qwenTest ? qwenServer.number:0,"transcripts":logTranscripts ? 1:0])
        // Preload local weights for the first command. No audio engine,
        // Accessibility query or screen observation starts at launch.
        whisper?.warm()
        if useGemmaSpeech { speechWorker?.warm() }
        updateIndex()
        if UserDefaults.standard.object(forKey:Self.shortcutKey) as? Bool ?? true {
            setShortcut(true)
        }
        if UserDefaults.standard.object(forKey:Self.pushToTalkKey) as? Bool ?? true {
            setPushToTalk(true)
        }
    }

    func setShortcut(_ enabled: Bool) {
        if enabled {
            do { try shortcut.register(hotkey) }
            catch { outcome = .error; status = error.localizedDescription; return }
        } else {
            shortcut.unregister()
        }
        shortcutEnabled = enabled
        preferences.set(enabled, forKey: Self.shortcutKey)
    }

    func setPushToTalk(_ enabled: Bool) {
        if enabled {
            do { try pushToTalk.register(pushToTalkHotkey) }
            catch { outcome = .error; status = error.localizedDescription; return }
        } else {
            pushToTalk.unregister()
        }
        pushToTalkEnabled = enabled
        preferences.set(enabled, forKey: Self.pushToTalkKey)
    }

    /// Updates the global wake-up shortcut immediately, rolling back if macOS reports a conflict.
    @discardableResult
    func updateHotkey(_ newShortcut: VoiceShortcut) -> String? {
        if pushToTalkEnabled && newShortcut == pushToTalkHotkey {
            return "\(newShortcut.displayString) is already used by Push-to-Command."
        }
        let previous = hotkey
        let wasEnabled = shortcutEnabled
        if wasEnabled {
            do {
                try shortcut.register(newShortcut)
            } catch {
                try? shortcut.register(previous)
                outcome = .error
                status = error.localizedDescription
                return error.localizedDescription
            }
        }
        hotkey = newShortcut
        preferences.set(Int(newShortcut.keyCode), forKey: Self.shortcutCodeKey)
        preferences.set(Int(newShortcut.modifiers), forKey: Self.shortcutModifiersKey)
        if phase == .idle {
            status = "Wake-up shortcut set to \(newShortcut.displayString)."
        }
        CCTrace.event("voice.hotkey_changed", ["code": Int(newShortcut.keyCode), "mods": Int(newShortcut.modifiers)])
        return nil
    }

    /// Updates the global Push-to-Command (hold-to-speak) shortcut immediately, rolling back on conflict.
    @discardableResult
    func updatePushToTalkHotkey(_ newShortcut: VoiceShortcut) -> String? {
        if shortcutEnabled && newShortcut == hotkey {
            return "\(newShortcut.displayString) is already used by the Toggle shortcut."
        }
        let previous = pushToTalkHotkey
        let wasEnabled = pushToTalkEnabled
        if wasEnabled {
            do {
                try pushToTalk.register(newShortcut)
            } catch {
                try? pushToTalk.register(previous)
                outcome = .error
                status = error.localizedDescription
                return error.localizedDescription
            }
        }
        pushToTalkHotkey = newShortcut
        preferences.set(Int(newShortcut.keyCode), forKey: Self.pushToTalkCodeKey)
        preferences.set(Int(newShortcut.modifiers), forKey: Self.pushToTalkModifiersKey)
        if phase == .idle {
            status = "Push-to-Command set to hold \(newShortcut.displayString)."
        }
        CCTrace.event("voice.ptt_hotkey_changed", ["code": Int(newShortcut.keyCode), "mods": Int(newShortcut.modifiers)])
        return nil
    }

    func shutdown() {
        stopAutoScroll(silent: true)
        observeDesktop?(false)
        shortcut.unregister()
        pushToTalk.unregister()
        dismiss()
        model.unload()
        whisper?.unload()
        speechWorker?.unload()
        labelWorker?.unload()
    }

    func refresh() {
        microphone = AVCaptureDevice.authorizationStatus(for:.audio)
    }

    func chooseFolder() {
        guard phase == .idle else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Use E2B bundle"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try model.validate(url)
            model.unload()
            folder = url
            start()
            UserDefaults.standard.set(url,forKey:Self.folderKey)
            status = "Gemma E2B bundle selected."
        } catch { status = error.localizedDescription }
    }

    func toggle(fromShortcut: Bool = false) {
        if voiceSession { dismiss() }
        else if phase == .idle { begin(startCollapsed: fromShortcut && autoCollapseHUD) }
        else { cancel() }
    }

    /// Push-to-Command key pressed: starts listening immediately (even if muted/closed)
    /// without stealing focus, and waits until release before executing.
    func pushToTalkDown() {
        guard !pushToTalkHolding, phase != .interpreting, phase != .finishing else { return }
        CCTrace.event("ptt.down", ["phase": phase == .listening ? 1 : 0])
        if phase == .listening {
            listeningForPendingAnswer = false
            autoScrollListening = false
            pushToTalkOneShot = true
            pushToTalkHolding = true
            status = "Hold \(pushToTalkDisplay) · Release to run."
            return
        }
        guard phase == .idle else { return }
        let wasHidden = !(isPanelVisible?() ?? false)
        pushToTalkOneShot = true
        pushToTalkHolding = true
        pushToTalkBackground = wasHidden
        pushToTalkReleasedEarly = false
        begin(pushToTalk: true, background: wasHidden)
        if useAgenticLoop, qwenTest, let runtime = agentToolRuntime {
            let server = qwenServer
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard let self, self.pushToTalkHolding, self.qwenTest, self.qwenServer == server else { return }
                let snap = await runtime().observe("")
                guard self.pushToTalkHolding, self.qwenServer == server else { return }
                self.agentLoop.prewarmSnapshotForPTT(snapshot: snap, server: server)
            }
        }
    }

    /// Push-to-Command key released: stops the mic immediately, transcribes the held clip
    /// once with Whisper, executes in the background, and returns to muted/idle.
    func pushToTalkUp() {
        guard pushToTalkHolding else { return }
        pushToTalkHolding = false
        CCTrace.event("ptt.up", ["phase": phase == .listening ? 1 : 0])
        if phase == .requesting {
            pushToTalkReleasedEarly = true
            return
        }
        guard phase == .listening, whisperInput, let whisper else {
            pushToTalkOneShot = false
            return
        }
        let snapshot = level.capture()
        let savedPartial = bestPartialInUtterance
        let id = generation
        let hints = whisperHints()
        endTimer?.cancel()
        endTimer = nil
        cancelPartialDecode()
        stopAudio()

        guard let snapshot, snapshot.timing.voicedSeconds >= 0.10 else {
            pushToTalkOneShot = false
            let wasBackground = pushToTalkBackground
            if voiceSession {
                nextUtterance()
            } else if awaitingAnswer && lastTurnWasPushToTalk {
                listeningForPendingAnswer = true
                nextUtterance()
            } else {
                reset()
                if wasBackground && !awaitingAnswer {
                    panelOpen = false
                    observeDesktop?(false)
                    hideReply?()
                }
                status = "Hold \(pushToTalkDisplay) while speaking, then release to run."
            }
            return
        }

        phase = .finishing
        status = "Transcribing…"
        if pushToTalkBackground && !awaitingAnswer {
            let preview = savedPartial?.transcript.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            emitReply(preview.isEmpty ? "Transcribing…" : "\(preview)…", phase: .processing)
        }
        decoding?.cancel()
        decoding = Task { [weak self] in
            do {
                let result = try await whisper.transcribe(snapshot.clip, hints: hints)
                try Task.checkCancellation()
                guard let self, self.generation == id else { return }
                self.logText("speech.final", result.transcript)
                var chosen = result
                if !chosen.reliable, chosen.silence < 0.5, let partial = savedPartial, partial.reliable {
                    let partialWords = VoiceEndpoint.words(partial.transcript).split(separator: " ").count
                    let newWords = VoiceEndpoint.words(chosen.transcript).split(separator: " ").count
                    if partialWords >= 2 && newWords <= partialWords && partial.confidence > chosen.confidence + 0.05 {
                        chosen = partial
                        CCTrace.event("whisper.kept_partial", [
                            "partial_pct": Int(min(1, max(0, partial.confidence)) * 100),
                            "final_pct": Int(min(1, max(0, result.confidence)) * 100),
                        ], turn: id)
                    }
                }
                let text = chosen.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                CCTrace.event("ptt.final", [
                    "accepted": chosen.reliable ? 1 : 0,
                    "chars": text.count,
                    "confidence_pct": chosen.confidence.isFinite ? Int(min(1, max(0, chosen.confidence)) * 100) : 0,
                ], turn: id)
                self.pushToTalkOneShot = false
                let minChars = self.awaitingAnswer ? 2 : 3
                if chosen.isSilenceHallucination || text.count < minChars || chosen.confidence < 0.25 {
                    let wasBackground = self.pushToTalkBackground
                    if self.voiceSession {
                        self.nextUtterance()
                    } else if self.awaitingAnswer && self.lastTurnWasPushToTalk {
                        self.listeningForPendingAnswer = true
                        self.nextUtterance()
                    } else {
                        self.reset()
                        if wasBackground && !self.awaitingAnswer {
                            self.panelOpen = false
                            self.observeDesktop?(false)
                            self.hideReply?()
                        }
                        self.status = "Didn’t catch that. Hold \(self.pushToTalkDisplay) and try again."
                    }
                    return
                }
                if VoiceCommand.isMute(text) {
                    self.mute()
                    return
                }
                self.reading = chosen
                self.verified = chosen.reliable
                self.transcript = text
                self.lastTurnWasPushToTalk = true
                if self.pushToTalkBackground {
                    self.emitReply("\(text)…", phase: .processing)
                }
                // User physically held Push-to-Command to issue this request, so only treat
                // very low Whisper confidence (< 0.40) as uncertainASR; destructive actions
                // remain strictly confirmation-gated inside VoiceAgentLoop.
                self.process(text, id: id, readOnly: false, uncertainASR: chosen.confidence < 0.40, fromPushToTalk: true)
            } catch {
                guard let self, !Task.isCancelled, self.generation == id else { return }
                self.pushToTalkOneShot = false
                self.fail("Whisper could not transcribe the audio.")
            }
        }
    }

    // Display a typed entry point even if speech permission or the model is
    // missing. The panel stays nonactivating to preserve a foreground Pi tab.
    func typeCommand() {
        guard phase == .idle else { return }
        if useGemmaSpeech && useDesktopHints { speechWorker?.warm() }
        if !panelOpen {
            reset()
            transcript = ""
            status = "Type a command or click the microphone to speak."
        }
        panelOpen = true
        observeDesktop?(useDesktopHints)
        showPanel?()
        updateIndex()
    }

    func edit(_ text: String) {
        guard phase != .interpreting, phase != .finishing, text != transcript else { return }
        stopOpinion()
        if transcript.isEmpty { piTarget = currentEditor() }
        // The idle timer can expire even with an unfinished line or a
        // previous error in the field. Warm on the next edit without AX.
        if panelOpen, useDesktopHints, useNativeIndex, let labelWorker, !labelWorker.isReady,
           lastTypingWarm.map({ $0.duration(to:.now) >= .seconds(3) }) ?? true {
            lastTypingWarm = .now
            prepared.removeAll()
            labelWorker.warm()
        }
        if phase != .idle || outcome != .ready { reset() }
        transcript = text
        status = "Press Return to run. Esc cancels."
    }

    /// Loads a previous command into the Control computer input box for editing before running.
    func editCommand(_ text: String) {
        guard phase != .interpreting, phase != .finishing else { return }
        stopOpinion()
        if phase != .idle || outcome != .ready { reset() }
        panelOpen = true
        transcript = text
        status = "Edit command and press Return to run. Esc cancels."
        focusInputRequest &+= 1
        showPanel?()
    }

    /// Opens the floating Command Panel with the Recent commands drawer expanded.
    func openRecentCommands() {
        expandRecentHistory = true
        if !panelOpen {
            typeCommand()
        } else {
            showPanel?()
        }
    }

    /// Opens the local transcript log (`CC.log`) or reveals its folder if no log exists yet.
    func openTranscriptLog() {
        let fm = FileManager.default
        if fm.fileExists(atPath: CCTrace.file.path) {
            NSWorkspace.shared.open(CCTrace.file)
        } else {
            try? fm.createDirectory(at: CCTrace.folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(CCTrace.folder)
        }
    }

    private func mute() {
        logText("agent.reply","Microphone muted.")
        cancel()
        status = "Microphone muted."
        replyTurnID = UUID()
        emitReply(status, phase: .reply)
        if autoCollapseHUD && transcript.isEmpty {
            collapseHUDOnMute?()
        }
    }

    enum ExecutionBargeIn: Equatable {
        case mute
        case stop
    }

    /// Exact-match barge-in check for immediate "stop" or "mute" while inference/execution is running.
    /// Deliberately strict (1-2 word abort/mute utterances only) so room speech never interrupts a task.
    static func executionBargeInAction(_ text: String) -> ExecutionBargeIn? {
        if VoiceCommand.isMute(text) { return .mute }
        let norm = VoiceEndpoint.words(text)
        guard !norm.isEmpty else { return nil }
        switch norm {
        case "stop", "stop it", "stop now", "stop that", "cancel", "cancel it", "cancel that", "abort", "hold on", "wait stop":
            return .stop
        default:
            return nil
        }
    }

    /// Detects silent-room Whisper hallucinations that simply echo the comma-separated active
    /// visible-Space hint prompt (e.g. `"X, rex, herdr, anemll, forge,"`).
    static func isWhisperHintEcho(_ text: String, hints: [String]) -> Bool {
        guard !hints.isEmpty, text.contains(",") else { return false }
        let rawSegments = text.split(separator: ",").map { VoiceEndpoint.words(String($0)) }.filter { !$0.isEmpty }
        guard rawSegments.count >= 2 else { return false }
        // Real spoken commands with commas contain multi-word clauses; hint echoes are 1-2 word items.
        guard rawSegments.allSatisfy({ $0.split(separator: " ").count <= 2 }) else { return false }
        var hintTokens = Set<String>()
        for h in hints {
            let norm = VoiceEndpoint.words(h)
            if !norm.isEmpty { hintTokens.insert(norm) }
            for w in norm.split(separator: " ") { hintTokens.insert(String(w)) }
        }
        let matched = rawSegments.filter { seg in
            if hintTokens.contains(seg) { return true }
            let segWords = seg.split(separator: " ").map(String.init)
            return segWords.allSatisfy { sw in
                hintTokens.contains(sw) || (sw.count >= 3 && hintTokens.contains(where: { $0.hasPrefix(sw) || sw.hasPrefix($0) }))
            }
        }.count
        return matched * 2 >= rawSegments.count && matched >= 2
    }

    private func interruptExecution() {
        let keepSession = voiceSession
        let keepPanel = panelOpen
        stopAutoScroll(silent: true)
        stopExecutionBargeIn()
        inverseTab = nil
        forgetQuestion()
        clearContext?()
        reset(keepingSession: keepSession, hideExistingReply: false)
        stopOpinion()
        qwen.reset()
        if qwenTest { qwenStatus = "Ready" }
        piTarget = nil
        transcript = ""
        status = "Stopped."
        replyTurnID = UUID()
        emitReply("Stopped.", phase: .reply)
        if keepSession && keepPanel {
            nextUtterance()
        }
    }

    private func startExecutionBargeIn(id: UUID) {
        stopExecutionBargeIn()
        #if COMMAND_PANEL_TESTS
        if simulateSpeech { return }
        #endif
        guard voiceSession, whisper != nil,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        let bEngine = AVAudioEngine()
        let node = bEngine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return }
        let bLevel = VoiceLevel(collectAudio: true, maxSeconds: 6)
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            do {
                try node.installAudioTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                    let pcm = AVAudioPCMBuffer(copying: buffer)
                    bLevel.consume(pcm)
                }
            } catch { return }
        } else {
            node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                bLevel.consume(buffer)
            }
        }
        #else
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            bLevel.consume(buffer)
        }
        #endif
        bEngine.prepare()
        do { try bEngine.start() } catch { return }
        bargeInEngine = bEngine
        bargeInLevel = bLevel
        lastBargeInVoiced = 0.0
        bargeInTimer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 120_000_000) } catch { return }
                guard let self, self.generation == id,
                      (self.phase == .interpreting || self.phase == .finishing),
                      self.bargeInDecoding == nil,
                      let whisper = self.whisper else { continue }
                let timing = self.bargeInLevel.snapshot
                guard timing.voicedSeconds >= 0.14,
                      timing.voicedSeconds > self.lastBargeInVoiced + 0.12,
                      (timing.quiet >= 0.18 || timing.voicedSeconds - self.lastBargeInVoiced >= 0.35),
                      let snap = self.bargeInLevel.capture() else { continue }
                self.lastBargeInVoiced = snap.timing.voicedSeconds
                self.bargeInDecoding = Task { [weak self] in
                    let reading = try? await whisper.transcribe(snap.clip, hints: [])
                    guard let self, !Task.isCancelled, self.generation == id,
                          (self.phase == .interpreting || self.phase == .finishing) else { return }
                    self.bargeInDecoding = nil
                    guard let reading, !reading.isSilenceHallucination, reading.confidence >= 0.25,
                          let action = Self.executionBargeInAction(reading.transcript) else { return }
                    switch action {
                    case .mute:
                        CCTrace.event("barge_in.mute", ["confidence_pct": Int(min(1, max(0, reading.confidence)) * 100)], turn: id)
                        self.mute()
                    case .stop:
                        CCTrace.event("barge_in.stop", ["confidence_pct": Int(min(1, max(0, reading.confidence)) * 100)], turn: id)
                        self.interruptExecution()
                    }
                }
            }
        }
    }

    private func stopExecutionBargeIn() {
        bargeInTimer?.cancel()
        bargeInTimer = nil
        bargeInDecoding?.cancel()
        bargeInDecoding = nil
        bargeInEngine?.stop()
        bargeInEngine?.inputNode.removeTap(onBus: 0)
        bargeInEngine = nil
        bargeInLevel.discardAudio()
        lastBargeInVoiced = 0.0
    }

    func submit() {
        if let bargeIn = Self.executionBargeInAction(transcript),
           phase == .interpreting || phase == .finishing {
            switch bargeIn {
            case .mute:
                CCTrace.event("barge_in.mute", ["typed": 1])
                mute()
            case .stop:
                CCTrace.event("barge_in.stop", ["typed": 1])
                interruptExecution()
            }
            return
        }
        if whisperInput, phase == .listening {
            checkWhisper(level.snapshot,manual:true)
            return
        }
        guard phase != .interpreting, phase != .finishing, outcome != .success,
              !transcript.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return }
        if VoiceCommand.isMute(transcript) { mute(); return }
        #if COMMAND_PANEL_TESTS
        if phase == .listening {
            finish(.manual(transcript))
            return
        }
        #endif
        let instruction = transcript
        reset()
        process(instruction, id:generation)
    }

    private func reset(keepingSession: Bool = false, hideExistingReply: Bool = true) {
        indexing?.cancel()
        indexing = nil
        if !keepingSession { voiceSession = false }
        pushToTalkHolding = false
        pushToTalkOneShot = false
        pushToTalkReleasedEarly = false
        listeningForPendingAnswer = false
        autoScrollListening = false
        lastDisplayedPartial = nil
        if !awaitingAnswer && !isAutoScrolling {
            pushToTalkBackground = false
            lastTurnWasPushToTalk = false
        }
        clearTabChoice()
        if hideExistingReply && pending == nil && !isAutoScrolling { hideReply?() }
        generation = UUID()
        checkedLaunch = nil
        operation?.cancel()
        operation = nil
        releaseSpeech()
        phase = .idle
        outcome = .ready
    }

    // MARK: - Continuous Smooth Auto-Scroll ("Doom Scroll")

    var autoScrollBannerText: String {
        let arrow = autoScrollDirection == "up" ? "↑" : "↓"
        let appSuffix = autoScrollTargetApp.isEmpty ? "" : " · \(autoScrollTargetApp)"
        return "Doom scrolling \(autoScrollDirection) \(arrow) · \(autoScrollSpeed.title)\(appSuffix)"
    }

    /// Starts smooth 30 Hz pixel scrolling in the bound foreground window until the user says
    /// "stop", clicks Stop, presses Esc, or switches to another application.
    func startAutoScroll(pid: pid_t, appName: String, windowBounds: CGRect?, direction: String = "down", speed: String = "medium") -> String {
        stopAutoScroll(silent: true)
        autoScrollDirection = direction == "up" ? "up" : "down"
        autoScrollSpeed = AutoScrollSpeed.from(speed)
        autoScrollTargetPID = pid
        autoScrollTargetApp = appName
        isAutoScrolling = true
        autoScrollPrepare?(windowBounds)

        autoScrollKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor [weak self] in
                    self?.stopAutoScroll(reason: "Stopped scrolling.")
                }
            }
        }

        let maxTicks = 27_000 // ~15 min safety ceiling at 30 Hz
        CCTrace.event("autoscroll.start", ["dir": autoScrollDirection == "up" ? 1 : 0, "speed": autoScrollSpeed.rawValue])
        autoScrollTask = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                guard let self, self.isAutoScrolling else { return }
                let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                if let expected = self.autoScrollTargetPID, let frontPID, frontPID != expected {
                    self.stopAutoScroll(reason: "Stopped scrolling (app switched).")
                    return
                }
                let mag = self.autoScrollSpeed.pixelsPerTick
                let dy: Int32 = self.autoScrollDirection == "up" ? mag : -mag
                _ = self.autoScrollTick?(dy)
                ticks += 1
                if ticks >= maxTicks {
                    self.stopAutoScroll(reason: "Stopped scrolling (time limit).")
                    return
                }
                do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
            }
        }
        return autoScrollBannerText
    }

    /// Adjusts live auto-scroll speed or direction while keeping scrolling running.
    @discardableResult
    func adjustAutoScroll(action: String, direction: String? = nil) -> String {
        guard isAutoScrolling else { return "Not currently scrolling." }
        switch action {
        case "stop":
            stopAutoScroll(reason: "Stopped scrolling.")
            return "Stopped scrolling."
        case "faster":
            let nextRaw = min(AutoScrollSpeed.fast.rawValue, autoScrollSpeed.rawValue + 1)
            autoScrollSpeed = AutoScrollSpeed(rawValue: nextRaw) ?? .fast
        case "slower":
            let nextRaw = max(AutoScrollSpeed.slow.rawValue, autoScrollSpeed.rawValue - 1)
            autoScrollSpeed = AutoScrollSpeed(rawValue: nextRaw) ?? .slow
        default:
            break
        }
        if let direction, direction == "up" || direction == "down" {
            autoScrollDirection = direction
        }
        CCTrace.event("autoscroll.adjust", ["dir": autoScrollDirection == "up" ? 1 : 0, "speed": autoScrollSpeed.rawValue])
        let banner = autoScrollBannerText
        status = banner
        emitReply(banner, phase: .autoScroll)
        return banner
    }

    /// Stops doom scrolling immediately, tears down scoped hands-free stop-listening, and
    /// restores idle/hidden state cleanly.
    func stopAutoScroll(reason: String = "Stopped scrolling.", silent: Bool = false) {
        let wasActive = isAutoScrolling
        autoScrollTask?.cancel()
        autoScrollTask = nil
        if let monitor = autoScrollKeyMonitor {
            NSEvent.removeMonitor(monitor)
            autoScrollKeyMonitor = nil
        }
        isAutoScrolling = false
        autoScrollTargetPID = nil
        autoScrollTargetApp = ""
        let wasScopedListening = autoScrollListening
        autoScrollListening = false
        if wasScopedListening {
            releaseSpeech()
            if !voiceSession { phase = .idle }
        }
        if wasActive {
            CCTrace.event("autoscroll.stop")
        }
        if !silent && wasActive {
            status = reason
            let wasBackground = pushToTalkBackground
            emitReply(reason, phase: .reply)
            if wasBackground && !awaitingAnswer && !voiceSession {
                pushToTalkBackground = false
                lastTurnWasPushToTalk = false
                panelOpen = false
                observeDesktop?(false)
            }
        }
    }

    /// Pre-loop stop/speed/direction handler while Doom Scroll is active.
    /// Runs before `isImperativeNegation` so saying "stop" immediately halts scrolling.
    func handleAutoScrollVoice(_ text: String, isPartial: Bool) -> Bool {
        guard isAutoScrolling else { return false }
        let words = VoiceEndpoint.words(text)
        guard !words.isEmpty else { return false }
        let stopPhrases: Set<String> = [
            "stop", "stop scrolling", "stop scroll", "stop doom scroll", "stop doom scrolling",
            "stop auto scroll", "stop auto scrolling", "pause", "pause scrolling",
            "halt", "cancel", "enough", "wait", "hold on", "freeze",
            "dont scroll", "don t scroll", "no scroll", "no scrolling",
            "quit scrolling", "end scroll", "end scrolling"
        ]
        let negativeScrollStop = words.contains("scroll") && (
            words.hasPrefix("dont ") || words.hasPrefix("don t ") ||
            words.hasPrefix("no ") || words.hasPrefix("quit ") || words.hasPrefix("end ")
        )
        if stopPhrases.contains(words) || words.hasPrefix("stop ") || negativeScrollStop {
            stopAutoScroll(reason: "Stopped scrolling.")
            return true
        }
        guard !isPartial else { return false }
        let fasterPhrases: Set<String> = [
            "fast", "faster", "scroll fast", "scroll faster", "go fast", "go faster",
            "speed up", "bit faster", "a bit faster", "more fast", "too slow"
        ]
        if fasterPhrases.contains(words) {
            _ = adjustAutoScroll(action: "faster")
            return true
        }
        let slowerPhrases: Set<String> = [
            "slow", "slower", "scroll slow", "scroll slower", "go slow", "go slower",
            "slow down", "bit slower", "a bit slower", "more slow", "too fast", "way too fast"
        ]
        if slowerPhrases.contains(words) {
            _ = adjustAutoScroll(action: "slower")
            return true
        }
        if ["scroll up", "go up", "reverse", "scroll backwards", "scroll backward"].contains(words) {
            _ = adjustAutoScroll(action: "direction", direction: "up")
            return true
        }
        if ["scroll down", "go down"].contains(words) {
            _ = adjustAutoScroll(action: "direction", direction: "down")
            return true
        }
        return false
    }

    /// Direct UI confirmation/cancellation from non-activating buttons on ReplyBubble.
    func answerPending(approve: Bool) {
        answerPending(text: approve ? "yes" : "no")
    }

    /// Direct UI pick (0-based) for two-option disambiguation prompts.
    func answerPending(optionIndex: Int) {
        answerPending(text: optionIndex == 0 ? "first" : "second")
    }

    #if COMMAND_PANEL_TESTS
    func testConfigurePendingInVoiceSession(perform: @escaping @MainActor () async throws -> String) {
        panelOpen = true
        voiceSession = true
        ask([.init(name: "Test Action", resolve: perform)])
    }
    #endif

    private func answerPending(text: String) {
        guard awaitingAnswer, phase != .interpreting, phase != .finishing else { return }
        listeningForPendingAnswer = false
        pushToTalkHolding = false
        pushToTalkOneShot = false
        releaseSpeech()
        generation = UUID()
        if pushToTalkBackground {
            emitReply(
                text == "no" ? "Cancelled. Nothing changed." : "Working…",
                phase: text == "no" ? .reply : .processing
            )
        }
        process(text, id: generation, readOnly: false, fromUI: true)
    }

    // Reads can offer a button. Only an explicit switch request can also
    // arm a short spoken confirmation. Only the inverse is eligible for Undo.
    func offerTab(_ title: String, undo: Bool, perform: @escaping @MainActor () async throws -> String) {
        guard panelOpen, VoiceCommand.usableText(title) else { return }
        guard !previewOnly else { return }
        let choice = TabChoice(title:title,undo:undo,perform:perform)
        tabChoice = choice
        inverseTab = undo ? (choice,.now + .seconds(30)) : nil
    }

    func clearTabChoice() {
        if tabChoice != nil { tabChoice = nil }
    }

    func forgetQuestion() {
        questionTimer?.cancel()
        questionTimer = nil
        pending = nil
        remainder = nil
        feedbackTimer?.cancel()
        feedbackID = nil
    }

    func reportUse(_ id: UInt64, used: Bool) {
        guard feedbackID == id else { return }
        jeff?.reportUse(id,used)
        feedbackID = nil
    }

    func askToSwitch() {
        guard let choice = tabChoice, !choice.undo else { return }
        ask([.init(name:choice.title,resolve:choice.perform)],selection:true)
    }

    func acceptSpokenTab(literalAnswer: Bool) async throws -> String {
        guard clearSpokenTurn || (literalAnswer && checkedTabAnswer),
              let choice = tabChoice, !choice.undo else { throw CancellationError() }
        clearTabChoice()
        releasePanelFocus?()
        CCTrace.event("tabs.spoken_switch")
        return try await choice.perform()
    }

    func ask(_ options: [PendingQuestion.Option], turn: UInt64? = nil, selection: Bool = false) {
        forgetQuestion()
        guard panelOpen, !previewOnly, (1...2).contains(options.count) else { return }
        let seconds = guidedMode ? 45 : (!voiceSession ? 30 : (selection ? 15 : 10))
        let question = PendingQuestion(options:options,measurement:turn,seconds:seconds)
        pending = question
        CCTrace.event("clarify.ask",["choices":options.count,"expires_ms":seconds*1000])
        questionTimer = Task { [weak self] in
            do { try await Task.sleep(until:question.deadline,clock:.continuous) } catch { return }
            guard let self, self.pending?.id == question.id else { return }
            self.pending = nil
            self.remainder = nil
            self.clearTabChoice()
            if self.listeningForPendingAnswer {
                self.listeningForPendingAnswer = false
                self.releaseSpeech()
                if !self.voiceSession { self.phase = .idle }
            }
            if self.pushToTalkBackground {
                self.pushToTalkBackground = false
                self.lastTurnWasPushToTalk = false
                self.panelOpen = false
                self.observeDesktop?(false)
            }
            self.hideReply?()
            CCTrace.event("clarify.expired")
        }
    }

    private func replyToQuestion(_ text: String) async throws -> String? {
        let question = pending
        let continuation = remainder
        forgetQuestion()
        let words = VoiceEndpoint.words(text)
        if ["no","nope","no thanks","cancel","stop","never mind","nevermind","do not","don t"].contains(words) { clearContext?() }
        // “Yeah, I meant …” corrects the proposal. It never approves it.
        if words.range(of:#"^(?:yes|yeah) (?:i (?:meant|mean|said) |.+ tab$|(?:so )?(?:i ask you to )?go there$|it s not a tab )"#,options:.regularExpression) != nil {
            return nil
        }
        guard let question, .now < question.deadline else {
            if ["yes","yes please","yeah","go ahead","do it","no","cancel","stop","no the other one"].contains(VoiceEndpoint.words(text)) {
                return "No pending question. Nothing changed."
            }
            return nil
        }
        guard let reply = question.answer(text) else { return nil }
        clearTabChoice()
        switch reply {
        case .decline:
            if let turn = question.measurement { jeff?.reportIntent(turn,false) }
            agentLoop.cancelPendingTask()
            CCTrace.event("clarify.declined")
            return "Cancelled. Nothing changed."
        case .unclear:
            CCTrace.event("clarify.unclear")
            return "Unclear answer. Nothing changed."
        case .pick(let i):
            guard !previewOnly, clearTurn, question.options.indices.contains(i) else { return "Unclear answer. Nothing changed." }
            try Task.checkCancellation()
            releasePanelFocus?()
            let result = try await question.options[i].resolve()
            try Task.checkCancellation()
            if let turn = question.measurement { jeff?.reportIntent(turn,i == 0) }
            CCTrace.event("clarify.resolved",["option":i+1])
            if let continuation, continuation.question == question.id, completedAction, pending == nil {
                CCTrace.event("plan.resumed",["remaining":continuation.steps.count])
                return try await executePlan(VoicePlan(steps:continuation.steps),id:generation,target:nil,direct:true,
                                             resumed:continuation,prior:[result])
            }
            return result
        }
    }

    func chooseTab(_ choiceID: UUID) {
        guard !previewOnly, panelOpen, phase == .idle || phase == .listening, transcript.isEmpty, let choice = tabChoice,
              choice.id == choiceID else { return }
        forgetQuestion()
        reset(keepingSession:true)
        let id = generation
        phase = .interpreting
        status = "Checking the selected tab…"
        releasePanelFocus?()
        operation = Task {
            do {
                try Task.checkCancellation()
                let result = try await choice.perform()
                guard generation == id else { return }
                complete(result, status:result)
            } catch {
                if generation == id { commandFailed(error.localizedDescription) }
            }
        }
    }

    func cancel() {
        stopAutoScroll(silent: true)
        inverseTab = nil
        forgetQuestion()
        clearContext?()
        reset()
        stopOpinion()
        qwen.reset()
        if qwenTest { qwenStatus = "Ready" }
        piTarget = nil
        transcript = ""
        status = "Command cancelled."
    }

    func dismiss() {
        cancel()
        prepared.removeAll()
        labelWorker?.unload()
        forgetQuestions?.cancel()
        recent.removeAll()
        panelOpen = false
        observeDesktop?(false)
        closePanel?()
    }

    private func fail(_ message: String) {
        logText("agent.review",message)
        forgetQuestion()
        CCTrace.event("turn.review")
        qwenActiveKind = nil
        reset()
        outcome = .error
        status = message
    }

    private func begin(pushToTalk: Bool = false, background: Bool = false, startCollapsed: Bool = false) {
        // Clicking the mic is a valid way to answer an on-screen typed offer.
        if !panelOpen || !transcript.isEmpty { forgetQuestion() }
        CCTrace.event("mic.start", ["ptt": pushToTalk ? 1 : 0, "bg": background ? 1 : 0, "pill": startCollapsed ? 1 : 0])
        reset(hideExistingReply: !(pushToTalk && background))
        replyTurnID = UUID()
        lastDisplayedPartial = nil
        if pushToTalk {
            pushToTalkOneShot = true
            pushToTalkHolding = true
            pushToTalkBackground = background
            pushToTalkReleasedEarly = false
        }
        transcript = ""
        voiceSession = !pushToTalk
        panelOpen = true
        observeDesktop?(useDesktopHints)
        if pushToTalk && background {
            // Stay transparent: keep the hidden Command Panel closed and show only
            // the lightweight floating ReplyBubble pill while holding/executing.
            emitReply("Hold \(pushToTalkDisplay) · Listening…", phase: .listening)
        } else if startCollapsed {
            (showPanelCollapsed ?? showPanelPassive ?? showPanel)?()
        } else if pushToTalk {
            (showPanelPassive ?? showPanel)?()
        } else {
            showPanel?()
        }
        #if COMMAND_PANEL_TESTS
        if simulateSpeech { nextUtterance(); return }
        #endif
        guard let whisper else {
            fail("Whisper is unavailable. Install the Core AI speech model or type a command.")
            return
        }
        whisper.warm()
        let id = generation
        phase = .requesting
        status = pushToTalk ? "Hold \(pushToTalkDisplay) · Listening…" : "Checking microphone access…"
        operation = Task {
            do {
                try await authorize()
                try Task.checkCancellation()
                guard id == generation else { return }
                operation = nil
                if pushToTalk && self.pushToTalkReleasedEarly {
                    let wasBg = self.pushToTalkBackground
                    self.reset()
                    if wasBg && !self.awaitingAnswer {
                        self.panelOpen = false
                        self.observeDesktop?(false)
                        self.hideReply?()
                    }
                    self.status = "Hold \(self.pushToTalkDisplay) while speaking, then release to run."
                    return
                }
                nextUtterance()
            } catch {
                if id == generation { fail(error.localizedDescription) }
            }
        }
    }

    private func clearLivePartialBubbleIfNeeded() {
        guard lastDisplayedPartial != nil else { return }
        lastDisplayedPartial = nil
        if !awaitingAnswer && !isAutoScrolling {
            hideReply?()
        }
    }

    // Keep the existing panel, reply and any explicit confirmation. Reopening
    // the panel here would take keyboard focus back from the user's app.
    private func nextUtterance() {
        guard (voiceSession || pushToTalkOneShot || listeningForPendingAnswer || autoScrollListening), panelOpen else { return }
        generation = UUID()
        lastDisplayedPartial = nil
        replyTurnID = UUID()
        releaseSpeech()
        transcript = ""
        ending = nil
        prefixAtPause = nil
        wordGap = nil
        checkedLaunch = nil
        level = VoiceLevel(collectAudio:true,maxSeconds:24)
        lastRollCount = 0
        lastRevision = .now
        piTarget = currentEditor()
        updateIndex()
        #if COMMAND_PANEL_TESTS
        if simulateSpeech {
            phase = .listening
            status = listeningHint
            return
        }
        #endif
        guard AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {
            refresh()
            fail("Microphone access changed. Check Privacy & Security.")
            return
        }
        do { try listen(generation) }
        catch { fail(error.localizedDescription) }
    }

    private var listeningHint: String {
        if pushToTalkHolding {
            return "Hold \(pushToTalkDisplay) while speaking · Release to run."
        }
        return "Speak, then pause to run. Say “mute” to pause listening."
    }

    private func authorize() async throws {
        defer { refresh() }
        if AVCaptureDevice.authorizationStatus(for:.audio) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for:.audio)
        }
        try Task.checkCancellation()
        guard AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {
            throw VoiceFailure("Enable Microphone for ANEMLL in Privacy & Security.")
        }
    }

    private func listen(_ id: UUID) throws {
        let engine = AVAudioEngine()
        let node = engine.inputNode
        let format = node.outputFormat(forBus:0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw VoiceFailure("No microphone available. Check Sound → Input.")
        }
        whisperInput = true
        let level = self.level
        #if compiler(>=6.4)
        if #available(macOS 27, *) {
            try node.installAudioTap(onBus:0,bufferSize:1024,format:format) { buffer, _ in
                let pcm = AVAudioPCMBuffer(copying:buffer)
                level.consume(pcm)
            }
        } else {
            node.installTap(onBus:0,bufferSize:1024,format:format) { buffer, _ in
                level.consume(buffer)
            }
        }
        #else
        node.installTap(onBus:0,bufferSize:1024,format:format) { buffer, _ in
            level.consume(buffer)
        }
        #endif
        self.engine = engine
        engine.prepare()
        try engine.start()
        CCTrace.event("mic.ready")
        // A short follow-up may never produce a stable streaming prefix.
        // Warm only the visible tab vocabulary, off the audio callback.
        if useDesktopHints, pending == nil, let speechContext {
            hintRead = Task(priority:.utility) { [weak self] in
                let context = await speechContext()
                guard !Task.isCancelled, let self, self.generation == id,
                      self.phase == .listening, self.useDesktopHints, !self.draftInProgress,
                      self.scene.tabs.isEmpty else { return }
                self.scene = context
            }
        }
        phase = .listening
        status = listeningHint
        endTimer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds:80_000_000) } catch { return }
                guard let self, self.generation == id, self.phase == .listening else { return }
                self.checkEndpoint()
            }
        }
        // Idle capture retains only a rolling lead-in. The bounded clip,
        // rather than a wall-clock session timer, limits each utterance.
    }

    private func cancelPartialDecode() {
        partialDecoding?.cancel()
        partialDecoding = nil
    }

    private func resetPartial() {
        cancelPartialDecode()
        partialPreparing?.cancel()
        partialPreparing = nil
        previousPartialWords = []
        stablePartial = ""
        preparedPartial = ""
    }

    private func resetDecode() {
        resetPartial()
        decoding?.cancel()
        decoding = nil
        captured = nil
        reading = nil
        verified = false
        matchingTabReadings = false
        confirmedApp = nil
        offerApp = nil
    }

    private func whisperHints() -> [String] {
        // Dictation and pending Yes/No replies should never be steered by desktop hints.
        guard !draftInProgress, pending == nil else { return [] }
        var apps = [String]()
        if useDesktopHints {
            let frontName = VoiceActions.foregroundApplication()?.localizedName
            if let frontName { apps.append(frontName) }
            // Only include foreground TTY process names when a terminal is actually in front,
            // never leak terminal tools from other Spaces into browser/native app speech.
            let frontNorm = frontName.map(VoiceEndpoint.words) ?? ""
            let isTerminalFront = ["terminal", "iterm", "iterm2", "rex", "ghostty", "wezterm", "alacritty", "kitty", "warp", "hyper"].contains(frontNorm)
            if isTerminalFront {
                apps += SpeechScene.terminalTools()
            }
            apps += SpeechScene.tabVocabulary(scene.tabs)
            // Visibility-first: include ONLY apps currently visible on this Space (never off-Space apps).
            if let visible = visibleAppNames?() {
                apps += visible
            }
        }
        return SpeechScene.whisperHints(custom: vocabulary, applications: apps)
    }

    private func decode(_ snapshot: (timing: VoiceEndpoint, clip: SpeechClip)) {
        guard let whisper else { fail("Whisper is unavailable. Type a command."); return }
        let id = generation
        captured = snapshot.timing
        let hints = whisperHints()
        lastWhisperHints = hints
        status = "Transcribing locally…"
        decoding = Task { [weak self] in
            do {
                let started = ContinuousClock.now
                let result = try await whisper.transcribe(snapshot.clip,hints:hints)
                // A weak answer may decline or identify a proposed tab. It
                // cannot approve any action, even during a confirmation.
                let shortReplyOK = !result.reliable && result.isShortAnswer &&
                    (self?.pending?.answer(result.transcript) == .decline ||
                     (self?.pending == nil && self?.awaitingTabAnswer?() == true && result.isTabNumber))
                CCTrace.event("whisper.final",["ms":CCTrace.milliseconds(since:started),"hints":hints.count,
                    "confidence_pct":result.confidence.isFinite ? Int(min(1,max(0,result.confidence))*100):0,
                    "accepted":(result.reliable || shortReplyOK) ? 1:0,"chars":result.transcript.count,
                    "hallucination":result.isSilenceHallucination ? 1:0],turn:id)
                try Task.checkCancellation()
                guard self?.generation == id else { return }
                self?.logText("speech.final",result.transcript)
                var verified = result.reliable || shortReplyOK
                var tabAgreement = false
                var confirmedApp: DesktopDirectory.AppEntry?
                var offerApp: DesktopDirectory.AppEntry?
                // A vocabulary prefix can bias recognition. Require the same
                // app target without hints before admitting an automatic launch
                // in legacy local mode (agentic loop handles fuzzy names via LLM).
                let bypassLaunchCheck = (self?.useAgenticLoop == true && self?.qwenTest == true && self?.agentToolRuntime != nil)
                if !bypassLaunchCheck, result.reliable, !hints.isEmpty,
                   case .open(let name) = try? VoiceCommand.resolve(result.transcript,label:"OPEN"),
                   self?.installed(name) == true, TabQuery.parse(result.transcript) == nil {
                    guard self?.level.snapshot.heardMoreSpeech(than:snapshot.timing) == false else { return }
                    let plain = try await whisper.transcribe(snapshot.clip,hints:[])
                    try Task.checkCancellation()
                    guard self?.generation == id else { return }
                    self?.logText("speech.without_hints",plain.transcript)
                    let same = VoiceEndpoint.Pause.launch(name).accepts(plain.transcript)
                    verified = plain.reliable && same
                    let app = DesktopDirectory.resolveApp(name)
                    // Only relax the launch threshold for an exact, unique
                    // installed name on two reliable full-utterance readings.
                    if verified, result.confidence >= 0.60,
                       app?.name.caseInsensitiveCompare(name) == .orderedSame {
                        confirmedApp = app
                    } else if same && !plain.reliable && !plain.isSilenceHallucination,
                              (0..<0.5).contains(plain.silence) {
                        offerApp = app
                    }
                    CCTrace.event("whisper.launch_check",["agreed":same ? 1:0,"plain_reliable":plain.reliable ? 1:0,
                        "plain_pct":plain.confidence.isFinite ? Int(min(1,max(0,plain.confidence))*100):0,
                        "exact_verified":confirmedApp == nil ? 0:1],turn:id)
                } else if result.reliable, (0.60..<0.70).contains(result.confidence), !hints.isEmpty,
                          self?.awaitingTabAnswer?() == true, !VoiceCommand.isDictation(result.transcript),
                          VoiceEndpoint.words(result.transcript).split(separator:" ").contains("tab") {
                    // Only a literal answer to a still-unresolved tab request
                    // can use this check. Agreement alone never selects a tab.
                    guard self?.level.snapshot.heardMoreSpeech(than:snapshot.timing) == false else { return }
                    let plain = try? await whisper.transcribe(snapshot.clip,hints:[])
                    try Task.checkCancellation()
                    guard self?.generation == id else { return }
                    if let plain {
                        self?.logText("speech.without_hints",plain.transcript)
                        tabAgreement = plain.reliable && plain.confidence >= 0.60 &&
                            VoiceEndpoint.words(plain.transcript) == VoiceEndpoint.words(result.transcript)
                    }
                    CCTrace.event("whisper.tab_check",["agreed":tabAgreement ? 1:0])
                }
                guard let self, self.generation == id, self.whisperInput,
                      !self.level.snapshot.heardMoreSpeech(than:snapshot.timing) else { return }
                var chosen = result
                var chosenVerified = verified
                if let prior = self.bestReadingInUtterance, prior.reliable {
                    let priorWords = VoiceEndpoint.words(prior.transcript).split(separator: " ").count
                    let newWords = VoiceEndpoint.words(result.transcript).split(separator: " ").count
                    if newWords <= priorWords && prior.confidence > result.confidence + 0.02 {
                        chosen = prior
                        chosenVerified = true
                        CCTrace.event("whisper.kept_prior", [
                            "prior_pct": Int(min(1, max(0, prior.confidence)) * 100),
                            "new_pct": Int(min(1, max(0, result.confidence)) * 100),
                        ], turn: id)
                    }
                }
                if chosen.reliable && (self.bestReadingInUtterance == nil || chosen.confidence >= (self.bestReadingInUtterance?.confidence ?? 0)) {
                    self.bestReadingInUtterance = chosen
                }
                if !chosen.reliable, chosen.silence < 0.5, let partial = self.bestPartialInUtterance, partial.reliable {
                    let partialWords = VoiceEndpoint.words(partial.transcript).split(separator: " ").count
                    let newWords = VoiceEndpoint.words(chosen.transcript).split(separator: " ").count
                    if partialWords >= 2 && newWords <= partialWords && partial.confidence > chosen.confidence + 0.05 {
                        chosen = partial
                        chosenVerified = partial.confidence >= 0.60
                        CCTrace.event("whisper.kept_partial", [
                            "partial_pct": Int(min(1, max(0, partial.confidence)) * 100),
                            "final_pct": Int(min(1, max(0, result.confidence)) * 100),
                        ], turn: id)
                    }
                }
                self.reading = chosen
                self.verified = chosenVerified
                self.matchingTabReadings = tabAgreement
                self.confirmedApp = confirmedApp
                self.offerApp = offerApp
                self.checkWhisper(self.level.snapshot)
            } catch {
                guard let self, !Task.isCancelled, self.generation == id,
                      !self.level.snapshot.heardMoreSpeech(than:snapshot.timing) else { return }
                self.fail("Whisper could not transcribe the audio. Check the Core AI model or type a command.")
            }
        }
    }

    // Speculative mid-speech pass for live display and read-only preparation.
    // Actions, launches, drafts, mute and error review stay gated on the final
    // post-pause decode. A pause immediately cancels any in-flight partial.
    private func decodePartial(_ snapshot: (timing: VoiceEndpoint, clip: SpeechClip)) {
        guard let whisper else { return }
        let id = generation
        let hints = whisperHints()
        lastPartialVoiced = snapshot.timing.voicedSeconds
        lastPartialElapsed = snapshot.timing.elapsed
        partialDecoding = Task { [weak self] in
            let result = try? await whisper.transcribe(snapshot.clip,hints:hints)
            guard let self, !Task.isCancelled, self.generation == id, self.whisperInput,
                  self.phase == .listening, self.captured == nil else { return }
            self.partialDecoding = nil
            guard let result else { return }
            self.logText("speech.partial",result.transcript)
            guard result.reliable else { return }
            let text = result.transcript
            let words = VoiceEndpoint.words(text).split(separator:" ")
            guard !words.isEmpty else { return }
            if self.isAutoScrolling && !self.pushToTalkHolding && self.handleAutoScrollVoice(text, isPartial: true) {
                if self.voiceSession { self.nextUtterance() }
                return
            }
            if !VoiceCommand.isDictation(text) && !VoiceCommand.isMute(text) {
                let prevWords = self.bestPartialInUtterance.map { VoiceEndpoint.words($0.transcript).split(separator: " ").count } ?? 0
                if words.count > prevWords || (words.count == prevWords && result.confidence >= (self.bestPartialInUtterance?.confidence ?? 0)) {
                    self.bestPartialInUtterance = result
                }
            }
            let common = zip(self.previousPartialWords,words).prefix(while:==).map(\.0)
            self.previousPartialWords = words
            let showLiveBubble = (self.pushToTalkBackground && self.pushToTalkHolding) || (self.hudCollapsed && self.voiceSession)
            if self.transcript.isEmpty {
                if self.pending == nil && !self.isAutoScrolling && !showLiveBubble {
                    self.hideReply?()
                }
                self.clearTabChoice()
                self.outcome = .ready
            }
            if self.transcript != text { self.transcript = text }
            if showLiveBubble && !self.awaitingAnswer && !self.isAutoScrolling && self.lastDisplayedPartial != text {
                self.lastDisplayedPartial = text
                self.emitReply(text, phase: .listening)
            }
            self.status = VoiceCommand.isDictation(text) ? "Pi draft · Listening…" : "Whisper · Listening…"
            let stable = common.count >= 2 ? common.joined(separator:" ") : ""
            if self.stablePartial != stable { self.stablePartial = stable }
            guard !stable.isEmpty, stable != self.preparedPartial,
                  !VoiceCommand.isDictation(text), !VoiceCommand.isMute(text),
                  !Self.isImperativeNegation(text) else { return }
            self.prepareFromPartial(stable,id:id)
        }
    }

    // Read-only warm-up triggered by a stable mid-speech prefix. Never mutates
    // desktop state, invokes remote advisors or commits an action.
    private func prepareFromPartial(_ stable: String, id: UUID) {
        preparedPartial = stable
        partialPreparing?.cancel()
        let hook = partialPrepare
        let warmDirectory = desktopDirectory != nil
        let warmTabs = speechContext != nil && (stable.contains("tab") || stable.contains("window"))
        let warmLabels = useDesktopHints && useNativeIndex && labelWorker != nil && ScreenLabels.accepts(stable)
        guard hook != nil || warmDirectory || warmTabs || warmLabels else { return }
        partialPreparing = Task { [weak self] in
            if let hook {
                await hook(stable)
                guard !Task.isCancelled, let self, self.generation == id, self.phase == .listening else { return }
            }
            if warmDirectory, let self, let directory = self.desktopDirectory {
                _ = await directory()
                guard !Task.isCancelled, self.generation == id, self.phase == .listening else { return }
            }
            if warmTabs, let self, let speechContext = self.speechContext {
                let snapshot = await speechContext()
                guard !Task.isCancelled, self.generation == id, self.phase == .listening else { return }
                self.scene = snapshot
            }
            guard let self, warmLabels, let labelWorker = self.labelWorker,
                  self.generation == id, self.phase == .listening else { return }
            if !labelWorker.isReady { labelWorker.warm(); return }
            if self.prepared.isEmpty, self.indexing == nil, let screenLabels = self.screenLabels,
               let source = await screenLabels(), !source.labels.isEmpty {
                guard !Task.isCancelled, self.generation == id, self.phase == .listening else { return }
                try? await labelWorker.prepare(source.labels)
                guard !Task.isCancelled, self.generation == id, self.phase == .listening else { return }
                self.prepared = Set(source.labels.map(\.hashValue))
            }
        }
    }

    // Decode one snapshot per pause, keeping capture live until the final
    // decision. While speech continues, run bounded partial passes for live
    // display and read-only preparation without authorizing any action.
    private func checkWhisper(_ timing: VoiceEndpoint, manual: Bool = false) {
        if level.captureFailed {
            transcript = ""
            fail("The microphone format changed. Please try again.")
            return
        }
        let rolled = level.rolledCount
        if rolled > lastRollCount {
            lastRollCount = rolled
            CCTrace.event("whisper.rolled", ["count": rolled])
        }
        if let captured, timing.heardMoreSpeech(than:captured) {
            CCTrace.event("whisper.continued")
            if let r = reading, r.reliable,
               bestReadingInUtterance == nil || r.confidence >= (bestReadingInUtterance?.confidence ?? 0) {
                bestReadingInUtterance = r
            }
            let priorVoiced = captured.voicedSeconds
            let priorElapsed = captured.elapsed
            prefixAtPause = reading?.reliable == true && VoiceCommand.isDictation(transcript) ? transcript : nil
            resetDecode()
            lastPartialVoiced = priorVoiced
            lastPartialElapsed = priorElapsed
            transcript = ""
            checkedLaunch = nil
            status = listeningHint
        }
        if pushToTalkHolding {
            // While holding Push-to-Command, stream live partial transcripts and speculative
            // scene observation, but never finalize on mid-sentence pauses — release executes.
            guard captured == nil, partialDecoding == nil,
                  timing.voicedSeconds >= Self.partialMinVoiced,
                  timing.voicedSeconds - lastPartialVoiced >= Self.partialStepVoiced,
                  timing.elapsed - lastPartialElapsed >= Self.partialStepElapsed,
                  let snapshot = level.capture() else { return }
            decodePartial(snapshot)
            return
        }
        if timing.quiet < 0.32 {
            guard !manual, captured == nil, partialDecoding == nil,
                  timing.voicedSeconds >= Self.partialMinVoiced,
                  timing.voicedSeconds - lastPartialVoiced >= Self.partialStepVoiced,
                  timing.elapsed - lastPartialElapsed >= Self.partialStepElapsed,
                  let snapshot = level.capture() else { return }
            decodePartial(snapshot)
            return
        }
        guard timing.voicedSeconds >= 0.10 else { return }
        if captured == nil {
            cancelPartialDecode()
            guard let snapshot = level.capture(), !snapshot.timing.heardMoreSpeech(than:timing) else { return }
            if pending == nil && !isAutoScrolling { hideReply?() }
            clearTabChoice()
            outcome = .ready
            decode(snapshot)
            return
        }
        guard let reading else { return }
        let text = reading.transcript
        // While Doom Scroll is active, handle stop/speed/direction voice controls immediately
        // as soon as Whisper finishes (before requestPause 1.2s and before isAmbientNoiseBlip
        // can discard a crisp ~0.25s "Stop" or "slow" utterance at 35-45% confidence).
        if isAutoScrolling && !reading.isSilenceHallucination && reading.confidence >= 0.20,
           handleAutoScrollVoice(text, isPartial: false) {
            transcript = ""
            if voiceSession || autoScrollListening { nextUtterance() }
            return
        }
        // Borderline Whisper confidence (42%-54%, e.g. "Doom scroll" at 53%): if the transcript
        // is an EXACT match for our tiny zero-LLM instant command table, accept it in one pass
        // instead of rejecting and making the user repeat it 2-3 times.
        if !verified, !draftInProgress, pending == nil,
           let fastBorderline = Self.borderlineInstantCommand(
                text: text,
                reading: reading,
                voicedSeconds: captured?.voicedSeconds ?? 0,
                timing: timing
           ) {
            guard !level.snapshot.heardMoreSpeech(than: timing) else { return }
            stopAudio()
            guard !level.captureFailed, !level.snapshot.heardMoreSpeech(than: timing) else {
                transcript = ""
                fail("Speech continued. Please repeat the whole command.")
                return
            }
            CCTrace.event("whisper.borderline_instant", [
                "confidence_pct": reading.confidence.isFinite ? Int(min(1, max(0, reading.confidence)) * 100) : 0,
                "launch": fastBorderline.readOnly ? 0 : 1,
            ])
            process(text, id: generation, readOnly: fastBorderline.readOnly)
            return
        }
        if !verified, !draftInProgress, pending == nil, !reading.isSilenceHallucination,
           (0.40...1).contains(reading.confidence), (0..<0.35).contains(reading.silence),
           !reading.reliable || offerApp != nil, SpeechChoice.eligible(text),
           case .open(let name) = try? VoiceCommand.resolve(text,label:"OPEN"),
           let app = DesktopDirectory.resolveApp(name) ?? DesktopDirectory.spokenSuggestion(name) {
            guard timing.quiet >= VoiceEndpoint.requestPause,
                  !level.snapshot.heardMoreSpeech(than:timing) else { return }
            stopAudio()
            guard !level.captureFailed, !level.snapshot.heardMoreSpeech(than:timing) else {
                transcript = ""
                fail("Speech continued. Please repeat the whole command.")
                return
            }
            process(text,id:generation,readOnly:true,launchOffer:app)
            return
        }
        // Weak speech can only describe an offer. It never becomes a
        // verified turn and cannot fall through to any other route.
        if !verified, pending == nil, !draftInProgress, browserTurn != nil,
           (0.40..<0.55).contains(reading.confidence), (0..<0.35).contains(reading.silence),
           !reading.isSilenceHallucination, let offer = BrowserInput.parse(text) {
            guard timing.quiet >= VoiceEndpoint.requestPause,
                  !level.snapshot.heardMoreSpeech(than:timing) else { return }
            stopAudio()
            guard !level.captureFailed, !level.snapshot.heardMoreSpeech(than:timing) else {
                transcript = ""
                fail("Speech continued. Please repeat the whole command.")
                return
            }
            process(text,id:generation,readOnly:true,browserOffer:offer)
            return
        }
        if !verified || (draftInProgress && !VoiceCommand.isDictation(text)) {
            guard timing.quiet >= VoiceEndpoint.requestPause else { return }
            guard !level.snapshot.heardMoreSpeech(than:timing) else { return }
            // Don't turn a rejected recognition into an executable typed
            // command. Drain this utterance and listen for a clean retry.
            let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let isAmbientNoiseBlip = !reading.reliable && (
                trimmedText.count <= 2 ||
                reading.confidence < 0.25 ||
                ((captured?.voicedSeconds ?? 0) < 0.35 && reading.confidence < 0.45)
            )
            if reading.isSilenceHallucination {
                transcript = ""
                // Drain the clip so the next timer tick cannot decode the
                // same silence again. Do not clear an outstanding offer.
                CCTrace.event("whisper.hallucination_ignored")
                clearLivePartialBubbleIfNeeded()
                nextUtterance()
            } else if isAmbientNoiseBlip {
                transcript = ""
                CCTrace.event("whisper.noise_ignored", [
                    "chars": trimmedText.count,
                    "confidence_pct": reading.confidence.isFinite ? Int(min(1, max(0, reading.confidence)) * 100) : 0,
                ])
                clearLivePartialBubbleIfNeeded()
                nextUtterance()
            } else if draftInProgress || VoiceCommand.isDictation(text) {
                transcript = ""
                fail("Unclear draft. Nothing pasted. Please dictate it again.")
            } else if reading.reliable {
                transcript = ""
                CCTrace.event("whisper.retry",["disagreement":1])
                commandFailed("The two readings disagreed. Please repeat the command.")
            } else {
                // While Doom Scroll is active, accept emergency voice controls ("stop", "slower",
                // "faster", "scroll up/down") even at lower Whisper confidence so short 1-word
                // "stop" commands never get rejected repeatedly.
                if isAutoScrolling && reading.confidence >= 0.25 && handleAutoScrollVoice(text, isPartial: false) {
                    transcript = ""
                    if voiceSession || autoScrollListening { nextUtterance() }
                    return
                }
                // Never forward Whisper-rejected (!reading.reliable) ambient speech to the planner:
                // low-confidence clips often echo Whisper prompt hints ("anemll, forge, Safari")
                // and waste multi-step Qwen/Vision turns. Stay quiet in the inline status bar.
                transcript = ""
                CCTrace.event("whisper.retry", [
                    "disagreement": 0,
                    "confidence_pct": reading.confidence.isFinite ? Int(min(1, max(0, reading.confidence)) * 100) : 0,
                ])
                status = "Didn’t catch that — listening…"
                clearLivePartialBubbleIfNeeded()
                nextUtterance()
            }
            return
        }
        if VoiceCommand.isMute(text) { mute(); return }
        if Self.isWhisperHintEcho(text, hints: lastWhisperHints) {
            transcript = ""
            CCTrace.event("whisper.hint_echo_ignored", ["chars": text.count])
            clearLivePartialBubbleIfNeeded()
            nextUtterance()
            return
        }
        if isAutoScrolling {
            if handleAutoScrollVoice(text, isPartial: false) {
                transcript = ""
                if voiceSession || autoScrollListening { nextUtterance() }
                return
            }
            if autoScrollListening && !voiceSession {
                // Scoped hands-free listener during Doom Scroll ignores unrelated room speech.
                transcript = ""
                nextUtterance()
                return
            }
        }
        if transcript != text { transcript = text }
        let instruction: String
        let readOnly: Bool
        if VoiceCommand.isDictation(text) {
            draftInProgress = true
            status = "Pi draft · Pause, say “over”, then pause. Return finishes manually."
            if let draft = timing.command(text,gap:nil,precedingText:prefixAtPause) {
                instruction = draft
            } else if manual {
                instruction = text
            } else { return }
            readOnly = false
        } else if let pending, pending.answer(text) != nil {
            // Never accept a partial, a weak affirmative or an expired offer.
            guard timing.quiet >= 0.40 else { return }
            guard reading.confidence >= 0.55 || pending.answer(text) == .decline else {
                if listeningForPendingAnswer {
                    transcript = ""
                    nextUtterance()
                    return
                }
                forgetQuestion()
                commandFailed("Unclear answer. Nothing changed.")
                return
            }
            instruction = text
            readOnly = true
        } else if listeningForPendingAnswer && pending != nil {
            // While briefly listening hands-free for a Push-to-Command Yes/No confirmation,
            // ignore unrelated room speech instead of running a new command.
            transcript = ""
            nextUtterance()
            return
        } else if manual {
            instruction = text
            readOnly = false
        } else if let fastPause = Self.whisperFastPause(text: text, reading: reading, timing: timing, installed: installed) {
            instruction = text
            readOnly = fastPause.readOnly
        } else {
            status = "Running after the pause…"
            guard let pause = timing.confirmedPause(text,installed:installed) else { return }
            instruction = text
            if case .launch = pause { readOnly = false } else { readOnly = true }
        }
        guard !level.snapshot.heardMoreSpeech(than:timing) else { return }
        stopAudio()
        guard !level.captureFailed, !level.snapshot.heardMoreSpeech(than:timing) else {
            transcript = ""
            fail("Speech continued. Please repeat the whole command.")
            return
        }
        process(instruction,id:generation,readOnly:readOnly)
    }

    #if COMMAND_PANEL_TESTS
    private func expire(after seconds: UInt64, id: UUID, allowGrace: Bool = false) {
        deadline?.cancel()
        deadline = Task {
            do { try await Task.sleep(nanoseconds:seconds * 1_000_000_000) } catch { return }
            expired(id,allowGrace:allowGrace)
        }
    }

    private func expired(_ id: UUID, allowGrace: Bool) {
        guard generation == id else { return }
        // A person can start speaking just before the scheduled rollover,
        // even before the first recognizer callback. Allow one bounded extension.
        if allowGrace, phase == .listening, level.snapshot.hasRecentSpeech {
            expire(after:10,id:id)
        } else if phase == .listening, transcript.isEmpty, voiceSession {
            nextUtterance()
        } else {
            fail("Microphone paused. Review the text and press Return to run.")
        }
    }

    #endif

    // Keep only the current revision's preflight. VoiceActions rechecks the
    // installed target just before launching, independently of this cache.
    private func installed(_ name: String) -> Bool {
        if let checkedLaunch, checkedLaunch.name == name { return checkedLaunch.installed }
        let found = (try? VoiceActions.application(name)) != nil
        checkedLaunch = (name,found)
        return found
    }

    /// Accepts borderline Whisper confidence (0.42–0.54) in a single pass ONLY when the
    /// transcript exactly matches the bounded zero-LLM instant command table (e.g. "Doom scroll",
    /// "Swipe left", "scroll up", "open rex") so users don't have to repeat exact commands 3 times.
    static func borderlineInstantCommand(
        text: String,
        reading: WhisperReading,
        voicedSeconds: Double,
        timing: VoiceEndpoint,
        resolveInstant: ((String) -> AgentToolCall?)? = nil
    ) -> (call: AgentToolCall, readOnly: Bool)? {
        guard !reading.isSilenceHallucination,
              (0.42..<0.55).contains(reading.confidence),
              (0..<0.40).contains(reading.silence),
              voicedSeconds >= 0.25,
              VoiceCommand.usableText(text),
              !VoiceCommand.isMute(text),
              !VoiceCommand.isDictation(text),
              let instant = resolveInstant?(text) ?? VoiceAgentLoop.instantCommandBeforeObserve(text) else {
            return nil
        }
        if case .openApp = instant {
            return timing.quiet >= 0.65 ? (instant, false) : nil
        }
        return timing.quiet >= 0.45 ? (instant, true) : nil
    }

    /// Cuts the artificial 0.75–0.87 s post-Whisper wait while preserving `VoiceEndpoint`'s
    /// full 1.2 s pause for low-confidence or mid-sentence trailing utterances:
    /// - Tier 1 (quiet >= 0.42 s): exact non-launch instant gestures (`scroll up`, `swipe right`, etc.)
    /// - Tier 2 (quiet >= 0.65 s): exact instant `open <app>` or tab query
    /// - Tier 3 (quiet >= 0.68 s): high-confidence (`>= 0.65`) reliable command with non-trailing ending
    static func whisperFastPause(
        text: String,
        reading: WhisperReading,
        timing: VoiceEndpoint,
        installed: (String) -> Bool,
        resolveInstant: ((String) -> AgentToolCall?)? = nil
    ) -> (readOnly: Bool, tier: Int)? {
        guard reading.reliable,
              VoiceCommand.usableText(text),
              !VoiceCommand.isMute(text),
              !VoiceCommand.isDictation(text) else { return nil }
        let words = VoiceEndpoint.words(text).split(separator: " ")
        guard !words.isEmpty else { return nil }
        if let instant = resolveInstant?(text) ?? VoiceAgentLoop.instantCommandBeforeObserve(text) {
            if case .openApp = instant {
                if timing.quiet >= 0.65 { return (readOnly: false, tier: 2) }
                return nil
            }
            if timing.quiet >= 0.42 { return (readOnly: true, tier: 1) }
            return nil
        }
        if TabQuery.parse(text) != nil, timing.quiet >= 0.65 {
            return (readOnly: true, tier: 2)
        }
        let trailingConnectors: Set<Substring> = [
            "and", "then", "to", "with", "in", "on", "for", "of", "or",
            "from", "into", "the", "a", "an", "at", "by", "that", "this"
        ]
        if reading.confidence >= 0.65,
           timing.quiet >= 0.68,
           let last = words.last, !trailingConnectors.contains(last) {
            if let name = timing.launchName(text), installed(name) {
                return (readOnly: false, tier: 3)
            }
            return (readOnly: true, tier: 3)
        }
        return nil
    }

    private func checkEndpoint(at now: ContinuousClock.Instant = .now) {
        let timing = level.snapshot
        meter = max(level.readMeter(),meter * 0.55)
        if whisperInput {
            checkWhisper(timing)
            return
        }
        #if COMMAND_PANEL_TESTS
        if transcript.isEmpty, status != listeningHint { status = listeningHint }
        if let comparison, timing.heardMoreSpeech(than:comparison.audio) {
            comparison.task.cancel()
            self.comparison = nil
        }
        if timing.quiet >= 0.30, lastRevision.duration(to:now) >= .milliseconds(200) {
            prepareComparison(transcript, timing:timing)
        }
        if let prefix = timing.command(transcript,gap:wordGap,precedingText:prefixAtPause) {
            finish(.dictation(prefix),observed:timing)
            return
        }
        if timing.quiet >= 0.38 && !transcript.isEmpty && VoiceCommand.ending(transcript) == nil {
            prefixAtPause = transcript
        }
        let pause = timing.pause(transcript,stableFor:lastRevision.duration(to:now),installed:installed)
        if let pause { finish(.pause(pause),observed:timing) }
        #endif
    }

    #if COMMAND_PANEL_TESTS
    // Compatibility route for offline simulated partial/final callbacks.
    private func received(_ text: String?, gap: Double?, final: Bool, failed: Bool, id: UUID,
                          alternatives: [String] = []) {
        guard generation == id, phase == .listening || phase == .finishing else { return }
        // On-device speech can end a silent request before our own deadline.
        // A recognizer failing immediately must not create a tight restart loop.
        if phase == .listening, (final || failed), transcript.isEmpty,
           text?.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty != false,
           level.snapshot.elapsed >= 1 {
            nextUtterance()
            return
        }
        if failed { fail("Speech recognition stopped. Type or edit the command and press Return."); return }
        guard let text else { return }
        // Stop the audio stream immediately. Ignore any queued final callback.
        if VoiceCommand.isMute(text) { mute(); return }
        if Self.isWhisperHintEcho(text, hints: lastWhisperHints) {
            transcript = ""
            CCTrace.event("whisper.hint_echo_ignored", ["chars": text.count])
            nextUtterance()
            return
        }
        self.alternatives = alternatives
        let previous = transcript
        let stableFor = lastRevision.duration(to:.now)
        if text != previous {
            let showLiveBubble = hudCollapsed && voiceSession && !awaitingAnswer && !isAutoScrolling
            if previous.isEmpty {
                if !showLiveBubble { hideReply?() }
                clearTabChoice()
                outcome = .ready
            }
            lastRevision = .now
            checkedLaunch = nil
            transcript = text
            if showLiveBubble && !final && lastDisplayedPartial != text {
                lastDisplayedPartial = text
                emitReply(text, phase: .listening)
            }
            if phase == .listening {
                if VoiceCommand.isDictation(text) {
                    status = "Pi draft · Pause, say “over”, then pause."
                } else if TabQuery.parse(text) != nil {
                    status = "Pause to check the tab bar."
                } else if case .open = try? VoiceCommand.resolve(text,label:"OPEN") {
                    status = "Pause to open the app. Esc cancels."
                } else if VoiceCommand.isQuestion(text) {
                    status = "Pause for an answer. Esc cancels."
                } else {
                    status = "Pause to check the request. Esc cancels."
                }
            }
        }
        wordGap = gap
        guard final else {
            ending?.observe(text)
            return
        }
        switch level.snapshot.decide(text,ending:ending,previous:previous,stableFor:stableFor,
                                     gap:gap,precedingText:prefixAtPause,installed:installed) {
        case .command(let instruction): resolveSpeech(instruction,id:id,readOnly:false)
        case .readOnly(let request): resolveSpeech(request,id:id,readOnly:true)
        case nil: fail("Review the transcript. Press Return to run or Esc to clear.")
        }
    }

    // Start during the normal end-of-speech pause. The result can never
    // trigger a command. Only the final Apple callback may consume it.
    private func prepareComparison(_ text: String, timing: VoiceEndpoint) {
        guard useGemmaSpeech, let speechWorker, speechWorker.isReady,
              SpeechChoice.eligible(text) else { return }
        var candidates = [text]
        for other in alternatives.prefix(3) where SpeechChoice.eligible(other) {
            if !candidates.contains(where:{ VoiceEndpoint.words($0) == VoiceEndpoint.words(other) }) {
                candidates.append(other)
            }
        }
        if let comparison {
            if !timing.heardMoreSpeech(than:comparison.audio),
               candidates.map(VoiceEndpoint.words) == comparison.candidates.map(VoiceEndpoint.words) { return }
            comparison.task.cancel()
            self.comparison = nil
        }
        guard let clip = level.audioSnapshot() else { return }
        let task = Task { try await speechWorker.compare(clip,candidates:candidates) }
        comparison = Comparison(audio:timing,clip:clip,candidates:candidates,task:task)
    }

    private func resolveSpeech(_ text: String, id: UUID, readOnly: Bool) {
        guard useGemmaSpeech, SpeechChoice.eligible(text) else {
            process(text,id:id,readOnly:readOnly)
            return
        }
        prepareComparison(text,timing:level.snapshot)
        guard let pending = comparison, !level.snapshot.heardMoreSpeech(than:pending.audio),
              VoiceEndpoint.words(pending.candidates[0]) == VoiceEndpoint.words(text) else {
            process(text,id:id,readOnly:readOnly)
            return
        }
        let context = scene
        comparison = nil
        releaseSpeech()
        phase = .interpreting
        status = "Checking speech locally…"
        // A slow auxiliary model must not hold the panel indefinitely.
        deadline = Task {
            do { try await Task.sleep(for:.milliseconds(1400)) } catch { return }
            guard generation == id else { return }
            operation?.cancel()
            process(text,id:id,readOnly:readOnly)
        }
        operation = Task {
            let reading = await withTaskCancellationHandler {
                try? await pending.task.value
            } onCancel: { pending.task.cancel() }
            guard !Task.isCancelled, generation == id else { return }
            deadline?.cancel()
            guard let reading else { process(text,id:id,readOnly:readOnly); return }
            let candidates = [text] + pending.candidates.dropFirst()
            switch SpeechChoice.choose(candidates,reading:reading,tabs:context.tabs,readOnly:readOnly) {
            case .original: process(text,id:id,readOnly:readOnly,clip:pending.clip)
            case .mute: mute()
            case .review:
                fail("Speech differed. Check the text, then press Return or Esc.")
            case .read(let revised):
                let current = await context.current()
                guard !Task.isCancelled, generation == id else { return }
                guard current else { commandFailed("The window changed. Ask again."); return }
                process(revised,id:id,readOnly:true)
            }
        }
    }

    private func finish(_ reason: VoiceEndpoint.Ending, observed: VoiceEndpoint? = nil) {
        // A new phrase may start while checking an installed app. Keep
        // listening if possible, otherwise require review after the tap stops.
        if let observed, level.snapshot.heardMoreSpeech(than:observed) { return }
        ending = reason
        phase = .finishing
        status = "Finishing speech…"
        endTimer?.cancel()
        stopAudio()
        if let observed, level.snapshot.heardMoreSpeech(than:observed) { ending = .review }
        expire(after:5,id:generation)
    }

    #endif

    private func stopAudio() {
        meter = 0
        engine?.stop()
        engine?.inputNode.removeTap(onBus:0)
        engine = nil
    }

    private func releaseSpeech() {
        whisperInput = false
        bestReadingInUtterance = nil
        bestPartialInUtterance = nil
        resetDecode()
        lastPartialVoiced = 0
        lastPartialElapsed = 0
        draftInProgress = false
        comparison?.task.cancel()
        comparison = nil
        hintRead?.cancel()
        hintRead = nil
        scene = SpeechScene()
        alternatives = []
        level.discardAudio()
        endTimer?.cancel()
        endTimer = nil
        deadline?.cancel()
        deadline = nil
        stopExecutionBargeIn()
        stopAudio()
    }

    private func remember(_ text: String, answer: String) {
        recent = Array(recent.suffix(1)) + [QuestionTurn(question:text,answer:answer)]
        forgetQuestions?.cancel()
        forgetQuestions = Task { [weak self] in
            do { try await Task.sleep(nanoseconds:120_000_000_000) } catch { return }
            self?.recent.removeAll()
        }
    }

    private func finishIgnored() {
        CCTrace.event("turn.ignored",["ms":CCTrace.milliseconds(since:turnStarted)])
        qwenActiveKind = nil
        operation = nil
        transcript = ""
        piTarget = nil
        outcome = .ready
        status = listeningHint
        clearLivePartialBubbleIfNeeded()
        if voiceSession { nextUtterance() }
        else { phase = .idle }
    }

    private func complete(_ result: String, status: String, privateView: Bool = false) {
        logText("agent.reply",privateView || result.hasSuffix("via OCR. No action taken.") ? "[local screen analysis]" : result)
        CCTrace.event("turn.complete",["ms":CCTrace.milliseconds(since:turnStarted),"pending":pending == nil ? 0:1])
        qwenActiveKind = nil
        operation = nil
        transcript = ""
        piTarget = nil
        outcome = .success
        lastDisplayedPartial = nil
        self.status = status
        let shouldAutoListenForAnswer = !voiceSession && awaitingAnswer && lastTurnWasPushToTalk &&
            whisper != nil && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let shouldAutoListenForScroll = !voiceSession && isAutoScrolling && !awaitingAnswer &&
            whisper != nil && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        listeningForPendingAnswer = shouldAutoListenForAnswer
        autoScrollListening = shouldAutoListenForScroll
        if !voiceSession && !shouldAutoListenForAnswer && !shouldAutoListenForScroll { phase = .idle }
        let finalPhase: ReplyPhase = awaitingAnswer ? .confirmation : (isAutoScrolling ? .autoScroll : .reply)
        emitReply(result, phase: finalPhase)
        if voiceSession || shouldAutoListenForAnswer || shouldAutoListenForScroll {
            nextUtterance()
        } else if pushToTalkBackground && !awaitingAnswer && !isAutoScrolling {
            pushToTalkBackground = false
            lastTurnWasPushToTalk = false
            panelOpen = false
            observeDesktop?(false)
        } else if !awaitingAnswer && !isAutoScrolling {
            lastTurnWasPushToTalk = false
        }
    }

    // Report a finished attempt once. Never repeat it. Keep a failed Pi draft
    // available for review, since delivery may have happened before an error.
    private func commandFailed(_ message: String) {
        let wasBackground = pushToTalkBackground
        lastDisplayedPartial = nil
        forgetQuestion()
        CCTrace.event("turn.stopped",CCTrace.turn == generation ? ["ms":CCTrace.milliseconds(since:turnStarted)] : [:],turn:generation)
        guard voiceSession, !VoiceCommand.isDictation(transcript) else {
            fail(message)
            if wasBackground {
                pushToTalkBackground = true
                emitReply(message, phase: .reply)
                pushToTalkBackground = false
                panelOpen = false
                observeDesktop?(false)
            } else if panelOpen && !VoiceCommand.isDictation(transcript) {
                emitReply(message, phase: .reply)
            }
            return
        }
        logText("agent.stopped",message)
        operation = nil
        clearTabChoice()
        outcome = .ready
        releasePanelFocus?()
        emitReply(message, phase: .reply)
        nextUtterance()
    }

    // This branch has no handles, synthetic input or command execution.
    // It is only reached for a request that had no known action.
    func pageSuggestion(_ text:String,names:[String]) async throws -> String? {
        guard useDesktopHints, useNativeIndex, let worker = labelWorker, worker.isReady,
              ScreenLabels.accepts(text) else { return nil }
        let labels = ScreenLabels(names.compactMap(QwenPrivacy.name))
        guard !labels.labels.isEmpty, let reading = try? await worker.match(text,labels:labels.labels,clip:nil) else { return nil }
        let best = labels.shortlist(reading)
        let question = "Which control fits this description? Consider what a conventional toolbar icon means. " + text
        guard !best.isEmpty, let i = try? await model.chooseLabel(question,labels:best,folder:folder,thinking:false),
              best.indices.contains(i) else { return nil }
        return best[i]
    }

    private func inspectNamedControl(_ text: String) async throws -> String? {
        let request = NativeRequest(text)
        guard request.intent == .inspect, !request.target.isEmpty,
              let screen = await screenLabels?(),
              let hit = screen.labels.first(where:{ request.names($0) && (screen.actions[$0] != nil || screen.rows[$0] != nil) })
        else { return nil }
        return try await nativeControl(hit,in:screen,request:request,allowAction:false)
    }

    // Exact AX hits, local ranking and the native page fallback all use the
    // same authority. A model may suggest a target but cannot permit a press.
    func nativeControl(_ label: String, in screen: ScreenLabels, request: NativeRequest,
                       allowAction: Bool = true, measurement: UInt64? = nil,
                       forceConfirmation: Bool = false) async throws -> String {
        let scope = screen.app.isEmpty ? "" : " in " + screen.app
        guard await screen.current() else { throw VoiceFailure("The window changed. Nothing clicked.") }
        try Task.checkCancellation()
        guard request.preservesIdentifiers(in:label) else {
            return "I couldn’t verify that exact identifier. Nothing changed."
        }
        let select = request.intent == .select
        let perform = screen.actions[label]
        let row = screen.rows[label]
        guard allowAction, request.intent != .inspect, perform != nil || row != nil,
              !select || row != nil || ["AXCell","AXRow"].contains(screen.roles[label] ?? "") else {
            screen.indicate?(label)
            CCTrace.event("action.inspect")
            return "Found “\(label)”\(scope). Nothing changed."
        }
        let verb = select || perform == nil ? "Select" : Self.actionPromptVerb(for:screen.roles[label])
        let sensitive = Self.isSensitiveAction(label) || Self.isSensitiveAction(request.words)
        let exact = request.names(label)
        let stateChange = ["turn on ","turn off ","enable ","disable "].contains(where:request.words.hasPrefix)
        let askFirst = forceConfirmation || request.referringBack || !clearTurn || !exact || sensitive || stateChange
        if previewOnly { return preview(verb.lowercased() + " “\(label)”" + scope + (askFirst ? " after confirmation" : "")) }
        let execute: @MainActor () async throws -> String = { [weak self] in
            try Task.checkCancellation()
            guard let self, !self.previewOnly else { throw CancellationError() }
            self.nativeDispatchStarted = true
            let result: String
            if let perform { result = try await perform(!select) }
            else if let row { result = try await row() }
            else { throw VoiceFailure("No control available.") }
            self.didPerformAction()
            return result
        }
        if !askFirst {
            CCTrace.event("action.direct",["exact":1,"activate":select ? 0:1])
            return try await execute()
        }
        screen.indicate?(label)
        CCTrace.event("action.confirm",["sensitive":sensitive ? 1:0,"exact":exact ? 1:0,"weak":clearTurn ? 0:1])
        ask([.init(name:label) {
            guard await screen.current() else { throw VoiceFailure("The window changed. Nothing clicked.") }
            return try await execute()
        }],turn:measurement,selection:true)
        return "\(verb) “\(label)”\(scope)? Say yes or no."
    }

    private func suggest(_ text: String, clip: SpeechClip?, opinion: Opinion?) async throws -> String? {
        guard useDesktopHints, let screenLabels,
              ScreenLabels.accepts(text) else { return nil }
        let request = NativeRequest(text)
        guard let screen = await screenLabels(), !screen.labels.isEmpty else { return nil }
        try Task.checkCancellation()
        let literal = screen.labels.filter { request.names($0) && (screen.actions[$0] != nil || screen.rows[$0] != nil) }
        if literal.count == 1, let label = literal.first {
            CCTrace.event("route.control.exact")
            return try await nativeControl(label,in:screen,request:request)
        }
        let matcher: LabelMatching
        var native = false
        if useGemmaSpeech, let speechWorker, speechWorker.isReady, clip != nil || !useNativeIndex {
            matcher = speechWorker
        } else if useNativeIndex, let labelWorker {
            matcher = labelWorker
            native = true
        }
        else if useGemmaSpeech, let speechWorker { matcher = speechWorker }
        else { return nil }
        if !matcher.isReady { matcher.warm() }
        status = "Looking for a visible match…"
        try Task.checkCancellation()
        // Allow a bounded cold start for a typed request after idle. Bind
        // the window before waiting, then recheck it after inference. An
        // active Qwen turn already had its own chance to suggest a target.
        if native, !matcher.isReady, !qwenTest {
            status = "Starting native label matching…"
            for _ in 0..<50 {
                if matcher.isReady { break }
                try await Task.sleep(for:.milliseconds(50))
            }
        }
        guard matcher.isReady else { throw VoiceFailure("Screen matching is warming up. Try again shortly.") }
        let result = try await matcher.match(text,labels:screen.labels,clip:clip)
        try Task.checkCancellation()
        let top = screen.shortlist(result)
        guard !top.isEmpty else { CCTrace.event("labels.no_match",["labels":screen.labels.count]); return nil }
        if logTranscripts, QwenPrivacy.allows(text) {
            let labels = top.enumerated().map { index,label in
                let kind = JeffShadow.kind(screen.roles[label])
                return "\(index+1) \(kind) · \(QwenPrivacy.name(label) ?? "[filtered]")"
            }
            logText("local.options",labels.joined(separator:" | "))
        }
        // No new desktop read, model retry or action depends on this optional
        // comparison. Compare identical lists or skip the diagnostic entirely.
        var shadow: Task<JeffChooser.Choice?,Never>?
        if let jeff, QwenPrivacy.allows(text), top.allSatisfy({ QwenPrivacy.name($0) == $0 }) {
            let items = top.map { JeffChooser.Candidate(name:$0,kind:JeffShadow.kind(screen.roles[$0])) }
            shadow = jeff.start(text,app:QwenPrivacy.name(screen.app) ?? "",
                window:QwenPrivacy.name(screen.window) ?? "",items:items)
        } else {
            CCTrace.event("jeff.skipped",["enabled":jeff == nil ? 0:1])
        }
        defer { shadow?.cancel() }
        // Keep option order stable. A window title or a closed menu entry
        // must not look like a visible button with the same name.
        let described = top.map { label in
            screen.roles[label].map { "\(label) (\(JeffShadow.kind($0)))" } ?? label
        }
        let choice = try await model.chooseLabel(text,labels:described,folder:folder,thinking:false)
        try Task.checkCancellation()
        var measured: UInt64?
        if let task = shadow, let jeff {
            let turn = UInt64.random(in:1...UInt64(UInt32.max))
            measured = turn
            var existing: (@MainActor () async -> Int)?
            if let opinion {
                existing = {
                    guard let reply = await opinion.value else { return -1 }
                    guard let name = reply.suggestion else { return reply.abstained ? 0 : -1 }
                    return top.firstIndex { $0.caseInsensitiveCompare(name) == .orderedSame }.map { $0+1 } ?? -2
                }
            }
            jeff.finish(task,turn:turn,count:top.count,gemma:choice,existingOpinion:existing)
            shadow = nil
        }
        CCTrace.event("gemma.shortlist",["visible":screen.labels.count,"items":top.count,"pick":choice.map{$0+1} ?? 0])
        let candidates = top.filter { (screen.rows[$0] != nil || screen.actions[$0] != nil) && request.preservesIdentifiers(in:$0) }
        func score(_ label: String) -> Double {
            guard let i = screen.labels.firstIndex(of:label), result.scores.indices.contains(i) else { return -1 }
            return result.scores[i]
        }
        let pair = candidates.count >= 2 && candidates[0] == top.first &&
            score(candidates[1]) >= 0.69 && abs(score(candidates[0])-score(candidates[1])) <= 0.035
        guard choice != nil || pair else { CCTrace.event("gemma.abstained"); return nil }
        try Task.checkCancellation()
        guard await screen.current() else { throw VoiceFailure("The window changed. Ask again.") }
        try Task.checkCancellation()
        let pick = choice.map { top[$0] } ?? candidates[0]
        if request.intent == .inspect {
            return try await nativeControl(pick,in:screen,request:request,allowAction:false)
        }
        if pair, candidates.prefix(2).contains(pick) {
            let other = candidates[0] == pick ? candidates[1] : candidates[0]
            if previewOnly { return preview("clarify “\(pick)” or “\(other)”") }
            let options = [pick,other].map { label in
                PendingQuestion.Option(name:label) { [weak self] in
                    guard let self else { throw CancellationError() }
                    let target = NativeRequest((request.intent == .select ? "select " : "click ") + label)
                    return try await self.nativeControl(label,in:screen,request:target,
                        forceConfirmation:Self.isSensitiveAction(request.words))
                }
            }
            ask(options,turn:choice == nil ? nil : measured,selection:true)
            return "“\(pick)” or “\(other)”? Say first or second."
        }
        guard choice != nil else { return nil }
        if screen.actions[pick] != nil || screen.rows[pick] != nil {
            return try await nativeControl(pick,in:screen,request:request,measurement:measured)
        }
        // A passive label cannot satisfy an action. Let the concurrently
        // requested second opinion finish before suggesting manual input.
        if opinion != nil { CCTrace.event("gemma.passive_pick"); return nil }
        if previewOnly { return preview("suggest “\(pick)”") }
        CCTrace.event("action.manual_only",["row":screen.rows[pick] == nil ? 0:1,"has_action":0])
        ask([.init(name:pick) {
            guard await screen.current() else { throw VoiceFailure("The window changed. Ask again.") }
            return "Confirmed “" + pick + "”. This control needs a manual click."
        }],turn:measured)
        if let measured, jeff?.feedback == true {
            feedbackID = measured
            feedbackTimer = Task { [weak self] in
                try? await Task.sleep(for:.seconds(20))
                if self?.feedbackID == measured { self?.feedbackID = nil }
            }
        }
        return "Did you mean “" + pick + "”? No action taken."
    }

    /// Returns true for destructive or irreversible controls that must always
    /// ask explicit user confirmation before executing.
    static func isSensitiveAction(_ label: String) -> Bool {
        let norm = VoiceEndpoint.words(label)
        let tokens = Set(norm.split(separator: " "))
        // Always gate destructive or payment verbs FIRST (so "Delete order history" is never exempted).
        let hardSensitiveWords: Set<Substring> = [
            "delete", "erase", "remove", "quit", "restart", "reboot",
            "format", "reset", "buy", "purchase", "pay", "transfer",
            "send", "submit", "publish", "post", "share", "invite", "upload", "checkout",
            "donate", "subscribe", "unsubscribe", "trash", "discard", "clear",
            "overwrite", "replace", "empty", "uninstall", "install", "revoke", "merge",
            "approve", "authorize", "accept", "allow", "confirm", "commit", "push", "disconnect"
        ]
        if !tokens.isDisjoint(with: hardSensitiveWords) { return true }
        // Read-only order history/navigation links ("Order History", "Your Orders",
        // "Returns & Orders", "Search all orders") are not purchases.
        let safeOrderViews = [
            "order history", "your orders", "my orders", "all orders",
            "returns orders", "returns and orders", "view order", "order details",
            "search orders", "search all orders", "past orders", "track order"
        ]
        if safeOrderViews.contains(where: { norm.contains($0) }) { return false }
        if tokens.contains("order") { return true }
        let sensitivePhrases = [
            "shut down", "log out", "sign out", "empty trash", "force quit",
            "close all", "close other", "close other tabs", "close all tabs", "close all windows"
        ]
        return sensitivePhrases.contains { norm.contains($0) }
    }

    /// Universal imperative-only negation guard (code owns refusal, never the model).
    /// Blocks imperative prohibitions ("don't click", "do not open", "never delete", "stop", "cancel",
    /// standalone "no") while allowing past-tense failure reports ("you didn't search", "you did not click",
    /// "why it cannot ..."), additive contrasts ("not just ..."), and "No, <positive instruction>" corrections
    /// so the planner can recover from incomplete or wrong steps on any app or site.
    static func isImperativeNegation(_ text: String) -> Bool {
        imperativeNegationReason(text) != nil
    }

    /// Returns the exact negation/abort word or phrase that blocked `text` before planning,
    /// or `nil` when the utterance is allowed through (powers explicit `Why` & reply flagging).
    static func imperativeNegationReason(_ text: String) -> String? {
        if VoiceCommand.isQuestion(text) { return nil }
        let normAll = TabQuery.instructionWords(text)
        let leadWords = normAll.split(separator: " ")
        guard !leadWords.isEmpty else { return nil }
        let isPayloadEntry = leadWords.first.map {
            ["type", "write", "paste", "copy", "clipboard", "put", "say"].contains($0)
        } == true
        let clauseToCheck: String
        if isPayloadEntry, let sep = text.firstIndex(where: { $0 == "," || $0 == ":" }) {
            clauseToCheck = TabQuery.instructionWords(String(text[..<sep]))
        } else if let sep = text.firstIndex(where: { $0 == "," || $0 == "." || $0 == ";" }),
                  let firstWord = leadWords.first,
                  (firstWord == "no" || (["you", "that", "it"].contains(firstWord)
                   && leadWords.prefix(5).contains(where: { ["didn", "didnt", "couldn", "couldnt", "wasn", "wasnt", "haven", "havent"].contains($0) }))) {
            let tail = TabQuery.instructionWords(String(text[text.index(after: sep)...]))
            clauseToCheck = tail.split(separator: " ").count >= 2 ? tail : normAll
        } else {
            clauseToCheck = normAll
        }
        var stripped = clauseToCheck
        for contrast in ["not just", "not only", "not merely"] {
            stripped = stripped.replacingOccurrences(of: contrast, with: "")
        }
        // Strip past-tense failure reports ("did not", "was not", "were not", "have not", "has not", "could not")
        // so complaints like "you did not search for X" reach the planner as corrections, NOT prohibitions.
        for pastReport in ["did not", "was not", "were not", "have not", "has not", "could not"] {
            stripped = stripped.replacingOccurrences(of: pastReport, with: "")
        }
        let words = stripped.split(separator: " ")
        let wordSet = Set(words)
        // Never swallow explicit UI dialog-dismissal commands ("cancel this dialog", "click cancel",
        // "you have File dialog open, cancel it") or compound redirect commands ("cancel that and
        // use stored connection", "cancel it, open Safari") as a pure agent-abort negation.
        let uiCancelContext: Set<Substring> = ["dialog", "dialogue", "sheet", "popup", "prompt", "window", "button", "alert", "file"]
        let hasPositiveRedirectAfterCancel: Bool = {
            guard let idx = words.firstIndex(of: "cancel") else { return false }
            let afterCancel = words.dropFirst(idx + 1)
            if let sep = afterCancel.firstIndex(where: { $0 == "and" || $0 == "then" }) {
                let tail = afterCancel.dropFirst(afterCancel.distance(from: afterCancel.startIndex, to: sep) + 1)
                return tail.count >= 2 && Set(tail).isDisjoint(with: ["don", "dont", "never", "stop", "cancel", "no", "not"])
            }
            return false
        }()
        let isUICancelCommand = wordSet.contains("cancel") && (
            !wordSet.isDisjoint(with: uiCancelContext)
                || hasPositiveRedirectAfterCancel
                || stripped.contains("click cancel")
                || stripped.contains("press cancel")
                || stripped.contains("hit cancel")
        )
        // Allow "stop" when used as a conditional stopping criterion inside a positive multi-step
        // instruction ("... if you see video editor, stop earlier", "scroll until ... and stop when ...")
        // or an explicit UI control click ("click stop", "press the stop button"), while always
        // blocking imperative abort commands ("stop", "please stop", "stop scrolling", "stop doing that").
        let isConditionalOrUIStop = wordSet.contains("stop")
            && words.count >= 4
            && words.first != "stop"
            && !(words.count >= 2 && words[1] == "stop" && ["please", "no", "hey", "ok", "okay", "wait"].contains(words[0]))
            && (!wordSet.isDisjoint(with: ["if", "when", "until", "once", "button"])
                || stripped.contains("click stop")
                || stripped.contains("press stop")
                || stripped.contains("hit stop"))
        var imperativeBlockers: Set<Substring> = [
            "don", "dont", "never", "avoid", "stop", "cancel",
            "won", "wont", "shouldn", "shouldnt"
        ]
        if isUICancelCommand {
            imperativeBlockers.remove("cancel")
        }
        if isConditionalOrUIStop {
            imperativeBlockers.remove("stop")
        }
        if let hit = words.first(where: { imperativeBlockers.contains($0) }) {
            switch hit {
            case "don", "dont": return "don't"
            case "won", "wont": return "won't"
            case "shouldn", "shouldnt": return "shouldn't"
            default: return String(hit)
            }
        }
        // Standalone "no" or clause-leading "no ..." (after positive follow-up stripping above)
        // is a refusal, whereas mid-sentence "there is no sound" is descriptive.
        if words == ["no"] || words.first == "no" { return "no" }
        // Bare "not" is only an imperative prohibition when clause-initial ("not that", "not now")
        // or immediately following a modal/prohibition auxiliary ("do not", "please not", "should not"),
        // NOT in contrastive corrections like "it's all in podcast, not in all podcast" or "open Safari not Chrome".
        if words.first == "not" { return "not" }
        let prohibitionAux: Set<Substring> = [
            "do", "please", "better", "rather", "lets", "let",
            "should", "will", "would", "must", "shall"
        ]
        for i in 1..<words.count where words[i] == "not" {
            if prohibitionAux.contains(words[i - 1]) { return "\(words[i - 1]) not" }
        }
        return nil
    }

    private static func actionPromptVerb(for role: String?) -> String {
        switch role {
        case "AXMenuItem": return "Run"
        case "AXRow", "AXCell": return "Open"
        case "AXCheckBox", "AXSwitch": return "Toggle"
        default: return "Click"
        }
    }

    private func stopOpinion() {
        opinionID = UUID()
        opinion?.cancel()
        opinion = nil
        qwenActiveKind = nil
        if qwenStatus == "Checking…" { qwenStatus = "Ready" }
    }

    // A local read or validated action can finish before the second opinion.
    // A newer request or opt-out supersedes the old opinion. Its task never
    // owns the recognition session, the reply bubble or an action handle.
    private func consult(_ text: String, question: Bool) -> Opinion? {
        stopOpinion()
        guard qwenTest else { CCTrace.event("qwen.skipped_off"); return nil }
        if qwenAvailability == .offline || qwenAvailability == .missingModel {
            CCTrace.event("qwen.skipped_offline",["server":qwenServer.number])
            return nil
        }
        guard QwenPrivacy.allows(text) else {
            qwen.reset()
            CCTrace.event("qwen.skipped_private")
            qwenStatus = "Local only · private or long input"
            return nil
        }
        let id = opinionID, server = qwenServer, hints = useDesktopHints
        let started = ContinuousClock.now
        CCTrace.event("qwen.request",["server":server.number,"hints":hints ? 1:0])
        qwenStatus = "Checking…"
        qwenActiveKind = "Qwen"
        let current = Opinion { [weak self, qwen] in
            guard !Task.isCancelled else { return nil }
            let result = try? await qwen.ask(text,question:question,hints:hints,server:server,
                                            logNames:{ [weak self] in self?.logTranscripts == true })
            guard !Task.isCancelled, let self, self.opinionID == id, self.qwenTest else { return nil }
            self.qwenActiveKind = nil
            if let availability = result?.availability { self.updateAvailability(availability) }
            self.qwenStatus = result?.label ?? "Unavailable · local only"
            CCTrace.event("qwen.complete",["ms":CCTrace.milliseconds(since:started),"server":server.number,
                "reply":result?.availability == .online ? 1:0,"picked":result?.suggestion == nil ? 0:1,
                "answer":result?.answer == nil ? 0:1,"abstain":result?.abstained == true ? 1:0])
            self.opinion = nil
            return result
        }
        opinion = current
        return current
    }

    private func unresolved(_ text: String, clip: SpeechClip?, opinion: Opinion?,
                            directory: DesktopDirectory.Snapshot? = nil) async throws -> String {
        let unmatched = VoiceFailure(directory.map(DesktopDirectory.diagnosticSummary) ??
                                     "No matching action. Name a visible tab, window or installed app.")
        guard !VoiceCommand.isDictation(text) else {
            agentLoop.recordRejectedCommand(utterance: text, reason: unmatched.localizedDescription, app: VoiceActions.foregroundApplication()?.localizedName ?? "")
            throw unmatched
        }
        // Conjunctions in real labels can look like multiple instructions.
        // Only permit a read-only lookup. Do not relax action eligibility.
        if !ScreenLabels.accepts(text) {
            let terms = VoiceEndpoint.words(text).split(separator:" ")
            if terms.contains("and"), SpeechChoice.eligible(text),
               ScreenLabels.accepts(terms.filter { $0 != "and" }.joined(separator:" ")),
               let hint = await worldResolve?(text,false) { return hint }
            agentLoop.recordRejectedCommand(utterance: text, reason: unmatched.localizedDescription, app: VoiceActions.foregroundApplication()?.localizedName ?? "")
            throw unmatched
        }
        // Hop 1: check active app menu bar and cross-app visible windows before
        // falling back to shallow control ranking or giving up.
        if let directory, let hit = DesktopDirectory.resolve(text,in:directory) {
            switch hit {
            case .answer(let reply):
                return reply
            case .menu(let item, let app):
                let request = NativeRequest(text)
                if request.intent == .activate, let runMenu = executeMenu, let pid = directory.frontPID,
                   !DesktopDirectory.isDestructiveMenu(item) {
                    let sensitive = Self.isSensitiveAction(item.title) || Self.isSensitiveAction(text)
                    let direct = clearTurn && request.names(item.title) && !sensitive
                    if previewOnly { return preview("run " + item.displayPath + " in " + app + (direct ? "" : " after confirmation")) }
                    let isCurrent = menuFocus?(pid)
                    guard menuFocus == nil || isCurrent != nil else { throw VoiceFailure("The active window changed.") }
                    if direct {
                        CCTrace.event("action.menu_direct")
                        let result = try await runMenu(pid,item,app)
                        didPerformAction()
                        return result
                    }
                    CCTrace.event("action.menu_confirm",["sensitive":sensitive ? 1:0])
                    ask([.init(name:item.title) { [weak self] in
                        guard let self, let now = await self.desktopDirectory?(), now.frontPID == pid, now.frontApp == app,
                              now.menus.filter({ $0 == item }).count == 1, isCurrent?() != false else {
                            throw VoiceFailure("The menu or window changed. Nothing executed.")
                        }
                        try Task.checkCancellation()
                        let result = try await runMenu(pid,item,app)
                        self.didPerformAction()
                        return result
                    }],selection:true)
                    return "Run “\(item.displayPath)” in \(app)? Say yes or no."
                }
                return "Found menu command “\(item.displayPath)” in \(app). No action taken."
            case .window(let win):
                let whereText = win.isFrontmost ? "front window" : "background window. Say “Open \(win.appName)” to bring it forward"
                return "Found window “\(win.title)” in \(win.appName) (\(whereText))."
            }
        }
        // A verified local hint can return before Qwen. The later opinion
        // then belongs only in the strip, never in the command field.
        let nativeFirst = opinion != nil && useDesktopHints && screenLabels != nil
        var localFailure: Error?
        if nativeFirst {
            do {
                if let hint = try await suggest(text,clip:clip,opinion:opinion) { return "Gemma · " + hint }
            } catch {
                // Never fall through after a possible write. A failed model
                // read can still use the independently validated advice.
                if nativeDispatchStarted { throw error }
                // A helper can disappear after the readiness check. An
                // already requested opinion still has its own focus check.
                // Never start another request or change the selected server.
                try Task.checkCancellation()
                localFailure = error
            }
        }
        let advice = await opinion?.value
        try Task.checkCancellation()
        if let advice, let name = advice.suggestion {
            if nativeFirst {
                let fresh = await advice.stillCurrent?()
                try Task.checkCancellation()
                guard fresh == true else {
                    qwen.reset()
                    if qwenTest { qwenStatus = "Window changed · ignored" }
                    throw VoiceFailure("The window changed. Ask again.")
                }
            }
            // If Qwen's suggestion matches a verified, executable local control
            // in the live foreground window, offer a real confirmation bound to
            // the local executor (never auto-executes from Qwen alone).
            let request = NativeRequest(text)
            if nativeFirst, advice.suggestionKind == .control, request.intent != .inspect,
               request.preservesIdentifiers(in:name), let screen = await screenLabels?(),
               screen.actions[name] != nil || screen.rows[name] != nil {
                CCTrace.event("qwen.control_proposal")
                return "Qwen · " + (try await nativeControl(name,in:screen,request:request,forceConfirmation:true))
            }
            return "Qwen suggests “" + name + "”. No action taken."
        }
        if let localFailure { throw localFailure }
        if !nativeFirst, let hint = try await suggest(text,clip:clip,opinion:opinion) { return hint }
        // Hop 3: cross-Space windows, retained cross-app tabs, and sparse-AX OCR rebuild.
        if let hop3 = await worldResolve?(text,false) { return hop3 }
        throw unmatched
    }

    /// Bounded Observe → Plan → Act → Re-observe loop (max 3 steps).
    /// Each step re-observes live desktop state after the previous action settles
    /// and pauses cleanly if any step needs user confirmation.
    private func executePlan(_ plan: VoicePlan, id: UUID, target: PiVoiceTarget?, direct: Bool,
                             resumed: PlanRemainder? = nil, prior: [String] = []) async throws -> String {
        CCTrace.event("plan.start", ["steps": plan.steps.count])
        guard !previewOnly else { throw CancellationError() }
        var owner = resumed?.owner
        var ownerPID = resumed?.pid
        var sameWindow = resumed?.sameWindow
        var receipts = prior
        for (index, step) in plan.steps.enumerated() {
            try Task.checkCancellation()
            guard generation == id else { throw CancellationError() }
            switch step {
            case .openApp(let app):
                status = "Step \(index + 1)/\(plan.steps.count): Opening \(app.name)…"
                clearContext?()
                releasePanelFocus?()
                let opened = try await execute(.open(app.name), target)
                try Task.checkCancellation()
                guard generation == id else { throw CancellationError() }
                receipts.append(opened)
                owner = app.name
            case .act(let subcommand):
                status = "Step \(index + 1)/\(plan.steps.count): \(subcommand)…"
                do {
                    if planSettleDelay > .zero { try await Task.sleep(for:planSettleDelay) }
                    guard let owner, let freshDirectory = await desktopDirectory?(),
                          let pid = freshDirectory.frontPID,
                          freshDirectory.frontApp?.caseInsensitiveCompare(owner) == .orderedSame,
                          ownerPID == nil || ownerPID == pid else {
                        throw VoiceFailure("The front app changed. Nothing else executed.")
                    }
                    if ownerPID == nil {
                        ownerPID = pid
                        sameWindow = menuFocus?(pid)
                    }
                    try Task.checkCancellation()
                    guard generation == id, menuFocus == nil || sameWindow?() == true else {
                        throw VoiceFailure("The active window changed. Nothing else executed.")
                    }
                    completedAction = false
                    let stepResult: String
                    if let pageAnswer = try await pageTurn?(subcommand, direct) {
                        stepResult = pageAnswer
                    } else if let tabAnswer = try await tabTurn?(subcommand) {
                        stepResult = tabAnswer
                    } else {
                        stepResult = try await unresolved(subcommand, clip: nil, opinion: nil,
                                                          directory: freshDirectory)
                    }
                    try Task.checkCancellation()
                    guard generation == id else { throw CancellationError() }
                    receipts.append(stepResult)
                    // If this step opened a confirmation prompt, pause cleanly so
                    // the user can answer "Yes" or "No" before any further step.
                    if let pending {
                        if index + 1 < plan.steps.count {
                            remainder = PlanRemainder(question:pending.id, steps:Array(plan.steps.dropFirst(index + 1)),
                                                      owner:owner,pid:pid,sameWindow:sameWindow)
                        }
                        CCTrace.event("plan.paused_confirm", ["step": index + 1])
                        return receipts.joined(separator: " · ")
                    }
                    if !completedAction {
                        CCTrace.event("plan.no_action",["step":index + 1])
                        return receipts.joined(separator:" · ") + (index + 1 < plan.steps.count ? " Remaining steps stopped." : "")
                    }
                } catch {
                    if error is CancellationError { throw error }
                    CCTrace.event("plan.stopped", ["step": index + 1])
                    if receipts.isEmpty { throw error }
                    return receipts.joined(separator: " → ") + ". Next step stopped: " + error.localizedDescription
                }
            }
        }
        CCTrace.event("plan.complete", ["steps": receipts.count])
        return receipts.joined(separator: " → ")
    }

    private func proposeLaunch(_ app:DesktopDirectory.AppEntry) -> String {
        if previewOnly { return preview("open " + app.name + " after confirmation") }
        CCTrace.event("launch.confirm")
        ask([.init(name:app.name) { [weak self] in
            guard let self, !self.previewOnly, DesktopDirectory.resolveApp(app.name) == app else {
                throw VoiceFailure("The installed application changed. Nothing opened.")
            }
            try Task.checkCancellation()
            self.clearContext?()
            return try await self.execute(.open(app.name),nil)
        }])
        return "Open \(app.name)? Say yes or no."
    }

    private func localInput(_ input:BrowserInput, direct:Bool,
                            handler:@MainActor (BrowserInput,Bool) async throws -> String) async throws -> String {
        stopOpinion()
        qwen.reset()
        if qwenTest { qwenStatus = "Handled locally · browser input" }
        CCTrace.event("route.browser.local",["address":input.mode == .address ? 1:0,
                      "submit":input.mode == .search ? 1:0,"proposal_only":direct ? 0:1,"qwen_called":0])
        return try await handler(input,direct)
    }

    private func process(_ text: String, id: UUID, readOnly: Bool = false, clip: SpeechClip? = nil,
                         browserOffer: BrowserInput? = nil, launchOffer: DesktopDirectory.AppEntry? = nil,
                         uncertainASR: Bool = false, fromPushToTalk: Bool = false, fromUI: Bool = false) {
        logText(whisperInput ? "speech.command" : "panel.command",text)
        listeningForPendingAnswer = false
        if !fromPushToTalk && hudCollapsed && voiceSession && !awaitingAnswer && !isAutoScrolling && !text.isEmpty {
            lastDisplayedPartial = text
            emitReply("\(text)…", phase: .processing)
        }
        if isAutoScrolling && handleAutoScrollVoice(text, isPartial: false) {
            releaseSpeech()
            if voiceSession || autoScrollListening {
                nextUtterance()
            } else {
                phase = .idle
            }
            return
        }
        completedAction = false
        nativeDispatchStarted = false
        // A correction can start a new inspection, never a new write.
        var text = text
        if let correction = VoiceEndpoint.words(text).firstMatch(of:#/^(?:no(?: wait)?|actually|i meant) (.+)$/#) {
            let rest = String(correction.1)
            let terms = Set(rest.split(separator:" "))
            if !terms.isDisjoint(with:["read","describe","inspect","analyze","analyse","see"]),
               terms.isDisjoint(with:["click","open","press","switch","paste","type","send","connect","delete","scroll","not","never"]),
               !terms.isDisjoint(with:["window","screen","display"]) {
                forgetQuestion()
                clearTabChoice()
                text = terms.contains("window") ? "Analyze this window" : "Analyze this screen"
                CCTrace.event("route.corrected_read")
            }
        }
        // A correction discards the old question and can propose a
        // different app. It never approves either action.
        let agenticCapable = useAgenticLoop && agentToolRuntime != nil && (qwenTest || agentLoop.hasLocalPlanner)
        var spokenCandidate = agenticCapable ? nil : launchOffer
        if !agenticCapable,
           whisperInput, verified, !text.contains("?"), TabQuery.instructionWords(text) == VoiceEndpoint.words(text) {
            let words = VoiceEndpoint.words(text)
            let launch = words.replacingOccurrences(of:#"^(?:no )?i (?:said|meant) (?=open |launch |start )"#,with:"",options:.regularExpression)
            if launch.hasPrefix("open ") || launch.hasPrefix("launch ") || launch.hasPrefix("start "),
               SpeechChoice.eligible(launch), case .open(let name) = try? VoiceCommand.resolve(launch,label:"OPEN") {
                if launch != words {
                    forgetQuestion()
                    spokenCandidate = DesktopDirectory.resolveApp(name) ?? DesktopDirectory.spokenSuggestion(name)
                } else if (reading?.confidence ?? 1) < 0.75 {
                    spokenCandidate = DesktopDirectory.spokenSuggestion(name)
                }
            }
        }
        let typed = fromUI || (!whisperInput && !voiceSession && !readOnly)
        let answeringPending = (pending != nil && pending?.answer(text) != nil)
        clearSpokenTurn = whisperInput && (
            (verified && (reading?.confidence ?? 0) >= (answeringPending ? 0.55 : 0.70)) ||
            (fromPushToTalk && answeringPending && !(reading?.isSilenceHallucination ?? true) && (reading?.confidence ?? 0) >= 0.45)
        )
        clearTurn = typed || clearSpokenTurn
        let clearEntry = typed || (clearSpokenTurn && (reading?.confidence ?? 0) >= 0.80)
        let exactLaunch = whisperInput && verified ? confirmedApp : nil
        let weakLaunch = whisperInput && !clearSpokenTurn && !readOnly
        let undo = inverseTab
        inverseTab = nil
        checkedTabAnswer = whisperInput && verified && matchingTabReadings
        turnStarted = .now
        CCTrace.event("turn.start",["speech":whisperInput ? 1:0,"chars":text.count,"qwen":qwenTest ? qwenServer.number:0],turn:id)
        indexing?.cancel()
        indexing = nil
        let enableBargeIn = voiceSession && whisperInput && !pushToTalkHolding && !fromPushToTalk
        releaseSpeech()
        transcript = text
        phase = .interpreting
        if enableBargeIn { startExecutionBargeIn(id: id) }
        let tabs = TabQuery.parse(text)
        status = tabs != nil ? "Reading tab titles…" : qwenTest ? "Interpreting command…" :
            "Gemma is interpreting locally. First load may take a minute."
        let target = piTarget
        operation = CCTrace.$turn.withValue(id) { Task {
            do {
                try Task.checkCancellation()
                guard generation == id else { return }
                if let spokenCandidate {
                    let answer = proposeLaunch(spokenCandidate)
                    complete(answer,status:answer)
                    return
                }
                let qwenOnline = qwenTest && qwenAvailability != .offline && qwenAvailability != .missingModel
                let localAgenticReady = agentLoop.hasLocalPlanner
                let agenticOnline = useAgenticLoop && !VoiceCommand.isDictation(text) &&
                    agentToolRuntime != nil && (qwenOnline || localAgenticReady)
                if let browserOffer, !agenticOnline {
                    guard let browserTurn, pending == nil else { throw VoiceFailure("Please repeat the search.") }
                    let answer = try await localInput(browserOffer, direct:false, handler:browserTurn)
                    guard generation == id else { return }
                    complete(answer,status:answer)
                    return
                }
                if pending == nil, ["undo","go back","undo tab switch"].contains(VoiceEndpoint.words(text)) {
                    if clearTurn, !previewOnly, let undo, .now < undo.until {
                        let result = try await undo.choice.perform()
                        guard generation == id else { return }
                        CCTrace.event("tabs.voice_undo")
                        complete(result,status:result)
                        return
                    }
                    // Only stop on "No recent tab switch to undo." for explicit tab-undo commands
                    // or legacy non-agentic mode; let "go back" fall through to browser Back (⌘[).
                    if VoiceEndpoint.words(text) != "go back" || !agenticOnline {
                        complete("No recent tab switch to undo.",status:"No change.")
                        return
                    }
                }
                if let answer = try await replyToQuestion(text) {
                    guard generation == id else { return }
                    complete(answer,status:answer)
                    return
                }
                // Primary Agentic Tool-Calling Loop: uses Qwen 35B (Green UI) when online,
                // and falls back seamlessly to in-process Core AI Gemma 4 E2B (Blue UI, ~0.4-0.5 s/step)
                // when Qwen is off, offline, or unreachable — keeping instant commands, all 18 tools,
                // local Vision, safety gates, and Retry/Why history working 100% offline.
                if agenticOnline, let makeRuntime = agentToolRuntime {
                    let requireConfirmForUncertainSpeech = browserOffer != nil || uncertainASR
                    // Universal imperative-only pre-loop negation guard (blocks "don't/do not/never/stop/cancel",
                    // allows past-tense failure feedback like "you didn't search ..." and explicit UI dialog
                    // dismissal like "cancel this dialog"). If auto-scroll is active, "stop" halts scrolling immediately.
                    if let negTrigger = Self.imperativeNegationReason(text) {
                        if isAutoScrolling {
                            stopAutoScroll(reason: "Stopped scrolling.")
                            complete("Stopped scrolling.", status: "Stopped scrolling.")
                            return
                        }
                        CCTrace.event("route.negation")
                        agentLoop.recordRejectedCommand(
                            utterance: text,
                            reason: "Blocked by negation guard (matched “\(negTrigger)”) before planning. Nothing changed — click Edit to rephrase.",
                            app: VoiceActions.foregroundApplication()?.localizedName ?? ""
                        )
                        throw VoiceFailure("No matching action — blocked by negation guard (“\(negTrigger)”). Nothing changed.")
                    }
                    stopOpinion()
                    qwen.reset()
                    let runtime = makeRuntime()
                    var activeServer = qwenServer
                    var usedLocalGemma = !qwenOnline
                    if usedLocalGemma {
                        status = localGemmaThinkingStatus
                        if qwenTest { qwenStatus = "Local · Gemma E2B…" }
                    } else {
                        qwenStatus = previewOnly ? "Agentic · preview…" : "Agentic · \(qwenServer.rawValue)…"
                    }
                    var outcome = try await agentLoop.run(
                        text, server: activeServer, runtime: runtime,
                        previewOnly: previewOnly, uncertainSpeech: requireConfirmForUncertainSpeech,
                        useLocalGemma: usedLocalGemma, guidedMode: guidedMode
                    )
                    try Task.checkCancellation()
                    guard generation == id else { return }
                    // Auto-failover to alternate Forge server (when distinct), then fall back to local Gemma 4 E2B!
                    if outcome == .unavailable && !usedLocalGemma {
                        let backup = activeServer.fallbackServer
                        var retry: VoiceAgentLoop.Outcome = .unavailable
                        if backup != activeServer {
                            CCTrace.event("agent.failover", ["from": activeServer.number, "to": backup.number])
                            qwenStatus = previewOnly ? "Agentic · \(backup.rawValue) preview…" : "Agentic · \(backup.rawValue)…"
                            retry = try await agentLoop.run(
                                text, server: backup, runtime: runtime,
                                previewOnly: previewOnly, uncertainSpeech: requireConfirmForUncertainSpeech,
                                useLocalGemma: false, guidedMode: guidedMode
                            )
                            try Task.checkCancellation()
                            guard generation == id else { return }
                        }
                        if retry != .unavailable {
                            activeServer = backup
                            outcome = retry
                        } else if localAgenticReady {
                            CCTrace.event("agent.fallback_gemma", ["from": backup.number])
                            usedLocalGemma = true
                            status = localGemmaThinkingStatus
                            qwenStatus = "Local · Gemma E2B…"
                            outcome = try await agentLoop.run(
                                text, server: activeServer, runtime: runtime,
                                previewOnly: previewOnly, uncertainSpeech: requireConfirmForUncertainSpeech,
                                useLocalGemma: true, guidedMode: guidedMode
                            )
                            try Task.checkCancellation()
                            guard generation == id else { return }
                        }
                    }
                    switch outcome {
                    case .replied(let reply):
                        if qwenTest { qwenStatus = usedLocalGemma ? "Local · Gemma E2B" : "Agentic · \(activeServer.rawValue)" }
                        releasePanelFocus?()
                        complete(reply, status: reply)
                        return
                    case .pausedForConfirmation(let prompt):
                        if qwenTest { qwenStatus = usedLocalGemma ? "Local · confirm" : "Agentic · confirm" }
                        complete(prompt, status: prompt)
                        return
                    case .ignored:
                        if qwenTest { qwenStatus = usedLocalGemma ? "Local · ignored" : "Agentic · ignored" }
                        finishIgnored()
                        return
                    case .unavailable:
                        if qwenTest { qwenStatus = "Agentic unavailable · local fallback" }
                        break
                    }
                }
                let question = VoiceCommand.isQuestion(text)
                let draft = VoiceCommand.isDictation(text)
                if let browserTurn, let input = BrowserInput.parse(text) ?? browserCorrection?(text) {
                    let answer = try await localInput(input,direct:clearEntry && !input.correction,handler:browserTurn)
                    guard generation == id else { return }
                    complete(answer,status:answer)
                    return
                }
                if !draft, let answer = try await textEntryTurn?(text,clearEntry) {
                    guard generation == id else { return }
                    stopOpinion()
                    qwen.reset()
                    if qwenTest { qwenStatus = "Handled locally · text entry" }
                    complete(answer,status:answer)
                    return
                }
                if !draft, tabs == nil, let inquiry = DesktopDirectory.AppInquiry(text),
                   let loadDirectory = desktopDirectory {
                    let snapshot = await loadDirectory()
                    try Task.checkCancellation()
                    guard generation == id else { return }
                    if let answer = inquiry.answer(text,in:snapshot) {
                        stopOpinion()
                        qwen.reset()
                        if qwenTest { qwenStatus = "Handled locally · applications" }
                        CCTrace.event("route.apps.local",["installed":snapshot.installedApps.count,"qwen_called":0])
                        releasePanelFocus?()
                        complete(answer,status:answer)
                        return
                    }
                }
                if !draft, tabs == nil, question, useDesktopHints,
                   let found = try await inspectNamedControl(text) {
                    try Task.checkCancellation()
                    guard generation == id else { return }
                    stopOpinion()
                    releasePanelFocus?()
                    complete(found,status:found)
                    return
                }
                // Bounded multi-step Observe → Plan → Act loop for compound
                // requests like "use Screen Sharing to connect to Remote Mac".
                if !draft, !question, clearTurn, tabs == nil {
                    let appsForPlan: [DesktopDirectory.AppEntry]
                    if let loadDirectory = desktopDirectory {
                        appsForPlan = (await loadDirectory()).installedApps
                    } else {
                        appsForPlan = DesktopDirectory.installedApps()
                    }
                    try Task.checkCancellation()
                    guard generation == id else { return }
                    if let plan = VoicePlan.parse(text, installedApps: appsForPlan) {
                        stopOpinion()
                        qwen.reset()
                        if qwenTest { qwenStatus = "Handled locally · multi-step plan" }
                        if previewOnly {
                            let steps = plan.steps.map { step -> String in
                                switch step { case .openApp(let app): return "open " + app.name
                                case .act(let action): return "recheck “" + action + "”" }
                            }
                            let result = preview(steps.joined(separator:" → "))
                            complete(result,status:result)
                            return
                        }
                        let result = try await executePlan(plan, id: id, target: target, direct: typed || clearSpokenTurn)
                        guard generation == id else { return }
                        complete(result, status: result)
                        return
                    }
                }
                // Resolve the complete application name before interpreting individual
                // words as scope ("screen", "page", etc.). Only a final, authorized
                // launch can reach the executor. A miss still permits page search.
                if !draft, !question, tabs == nil, SpeechChoice.eligible(text),
                   case .open(let name) = try? VoiceCommand.resolve(text,label:"OPEN") {
                    let apps = DesktopDirectory.appMatches(name)
                    if !apps.isEmpty {
                        stopOpinion()
                        qwen.reset()
                        CCTrace.event("route.app.local",["matches":apps.count,"read_only":readOnly ? 1:0,"qwen_called":0])
                        guard apps.count == 1, let app = apps.first else {
                            throw VoiceFailure("Several apps match “\(name)”. Nothing opened.")
                        }
                        guard !readOnly else {
                            complete("\(app.name) is installed.",status:"Read installed apps.")
                            return
                        }
                        if weakLaunch && app != exactLaunch && !previewOnly {
                            let reply = proposeLaunch(app)
                            complete(reply,status:reply)
                            return
                        }
                        if qwenTest { qwenStatus = "Handled locally · " + app.name }
                        status = "Opening " + app.name + "…"
                        clearContext?()
                        releasePanelFocus?()
                        try Task.checkCancellation()
                        guard generation == id else { return }
                        guard DesktopDirectory.resolveApp(name) == app else {
                            throw VoiceFailure("The installed app changed. Please try again.")
                        }
                        if previewOnly {
                            let result = preview("open " + app.name)
                            complete(result,status:result)
                            return
                        }
                        let result = try await execute(.open(name),target)
                        guard generation == id else { return }
                        CCTrace.event("launch.complete")
                        complete(result,status:result)
                        return
                    }
                    if let other = LocalAppIndex.shared.knownName(name) {
                        let message = "I found \(other) outside the standard application folders. Nothing opened."
                        complete(message,status:message)
                        return
                    }
                }
                // Inspect the document before an implicit “go to …” can be
                // interpreted as switching tabs or launching an application.
                if !draft, let answer = try await pageTurn?(text,typed || clearSpokenTurn) {
                    try Task.checkCancellation()
                    guard generation == id else { return }
                    stopOpinion()
                    qwen.reset()
                    if qwenTest { qwenStatus = "Handled locally · page and windows" }
                    CCTrace.event("route.page.local",["qwen_called":0])
                    releasePanelFocus?()
                    complete(answer,status:answer,privateView:["Whole screen ·","Previous screen ·","Focused window ·","On this page ·"].contains(where:answer.hasPrefix))
                    return
                }
                // Native inventories can answer a whole collection question.
                // Never turn a single model-selected label into a count.
                if !draft, let answer = try await tabTurn?(text) {
                    try Task.checkCancellation()
                    guard generation == id else { return }
                    stopOpinion()
                    qwen.reset()
                    if qwenTest { qwenStatus = "Handled locally · tabs" }
                    CCTrace.event("route.tabs.local",["qwen_called":0])
                    releasePanelFocus?()
                    complete(answer,status:answer)
                    return
                }
                // Hop 1 (directory-aware routing): answer desktop-state queries
                // ("Is MacTop running?", "What windows are open?", "Where is …?")
                // from live macOS state before screen-blind Q&A or narrow regexes.
                var directory: DesktopDirectory.Snapshot?
                if !draft, let loadDirectory = desktopDirectory {
                    let snapshot = await loadDirectory()
                    try Task.checkCancellation()
                    guard generation == id else { return }
                    directory = snapshot
                    if let hit = DesktopDirectory.resolve(text,in:snapshot) {
                        switch hit {
                        case .answer(let reply):
                            stopOpinion()
                            qwen.reset()
                            if qwenTest { qwenStatus = "Handled locally · directory" }
                            CCTrace.event("route.directory.local",["qwen_called":0])
                            releasePanelFocus?()
                            complete(reply,status:reply)
                            return
                        case .window(let win) where question:
                            let whereText = win.isFrontmost ? "front window" : "background window. Say “Open \(win.appName)” to bring it forward"
                            let reply = "Found window “\(win.title)” in \(win.appName) (\(whereText))."
                            stopOpinion()
                            qwen.reset()
                            if qwenTest { qwenStatus = "Handled locally · directory" }
                            CCTrace.event("route.directory.local",["qwen_called":0])
                            releasePanelFocus?()
                            complete(reply,status:reply)
                            return
                        case .menu, .window:
                            break
                        }
                    }
                }
                // Hop 3 (question pre-check): answer display, off-Space window, and
                // retained cross-Space tab queries before screen-blind Q&A.
                if !draft, question, let worldAnswer = await worldResolve?(text,true) {
                    try Task.checkCancellation()
                    guard generation == id else { return }
                    stopOpinion()
                    qwen.reset()
                    if qwenTest { qwenStatus = "Handled locally · world model" }
                    CCTrace.event("route.world.local",["qwen_called":0])
                    releasePanelFocus?()
                    complete(worldAnswer,status:worldAnswer)
                    return
                }
                // Start in parallel with local reads. Only the local handler
                // receives a command, confirmation or a reference to an app.
                if !draft, !question,
                   let negTrigger = Self.imperativeNegationReason(text) {
                    CCTrace.event("route.negation")
                    agentLoop.recordRejectedCommand(
                        utterance: text,
                        reason: "Blocked by negation guard (matched “\(negTrigger)”) before planning. Nothing changed — click Edit to rephrase.",
                        app: VoiceActions.foregroundApplication()?.localizedName ?? ""
                    )
                    throw VoiceFailure("No matching action — blocked by negation guard (“\(negTrigger)”). Nothing changed.")
                }
                let remote = consult(text,question:question && tabs == nil)
                let canRead = !qwenTest || GemmaClassifier.hasWeights(folder)
                let context = tabs == nil && !draft && canRead ? try await contextualRead?(text) : nil
                try Task.checkCancellation()
                guard generation == id else { return }
                let result: String
                var answeredByQwen = false
                if let context {
                    result = context
                    releasePanelFocus?()
                } else if let tabs {
                    if let tabLookup {
                        do {
                            result = try await tabLookup(tabs,text)
                        } catch {
                            try Task.checkCancellation()
                            if let hop3 = await worldResolve?(text,false) { result = hop3 }
                            else { throw error }
                        }
                    } else if let hop3 = await worldResolve?(text,false) {
                        result = hop3
                    } else {
                        throw VoiceFailure("Bring a window with tabs to the front.")
                    }
                    guard generation == id else { return }
                    releasePanelFocus?()
                } else if question {
                    let advice = await remote?.value
                    try Task.checkCancellation()
                    guard generation == id else { return }
                    if let answer = advice?.answer {
                        result = "Qwen · " + answer
                        answeredByQwen = true
                    } else if let name = advice?.suggestion {
                        result = "Qwen suggests “" + name + "”."
                        answeredByQwen = true
                    } else {
                        result = try await model.answer(text,folder:folder,history:recent)
                        guard generation == id else { return }
                        remember(text,answer:result)
                    }
                    releasePanelFocus?()
                } else {
                    // “Show me …” may parse as an app request. A failed
                    // desktop lookup must never turn it into a launch.
                    if !readOnly, draft, (try? VoiceCommand.resolve(text,label:"PASTE")) != nil {
                        if previewOnly {
                            let result = preview("paste into the active Pi draft")
                            complete(result,status:result)
                            return
                        }
                        let command = try await model.interpret(text,folder:folder)
                        try Task.checkCancellation()
                        guard generation == id else { return }
                        status = "Running command…"
                        clearContext?()
                        releasePanelFocus?()
                        result = try await execute(command,target)
                    } else {
                        result = try await unresolved(text,clip:clip,opinion:remote,directory:directory)
                        try Task.checkCancellation()
                        guard generation == id else { return }
                        releasePanelFocus?()
                    }
                }
                guard generation == id else { return }
                complete(result, status:context != nil ? "Read desktop context." :
                    tabs != nil ? "Read tab titles." : answeredByQwen ? "Answered by Qwen on \(qwenServer.rawValue)." :
                    question ? "Answered locally." : result)
            } catch {
                if generation == id { commandFailed(error.localizedDescription) }
            }
        } }
    }
}

#if COMMAND_PANEL_TESTS
// Exercise the recognizer callback and silence timer without a microphone.
extension VoiceControl {
    func simulateWhisperInput(_ source: VoiceLevel) {
        simulateSpeech = true
        if !voiceSession { toggle() }
        precondition(voiceSession && phase == .listening && whisper != nil)
        level = source
        whisperInput = true
        checkEndpoint()
    }

    func simulatePushToTalkDown(_ source: VoiceLevel) {
        simulateSpeech = true
        pushToTalkDown()
        precondition(phase == .listening && whisper != nil && pushToTalkHolding)
        level = source
        whisperInput = true
    }

    func simulateInput(_ source: VoiceLevel, context: SpeechScene = SpeechScene()) -> (String, Bool) -> Void {
        simulateSpeech = true
        toggle()
        scene = context
        return simulateNextInput(source)
    }
    func simulateNextInput(_ source: VoiceLevel) -> (String, Bool) -> Void {
        precondition(voiceSession && phase == .listening)
        let id = generation
        level = source
        checkEndpoint()
        return { [weak self] text, final in
            self?.received(text,gap:nil,final:final,failed:false,id:id)
        }
    }
    func simulateExpiry() { expired(generation,allowGrace:true) }
    func simulateTimer(stableFor: Duration? = nil) {
        checkEndpoint(at:stableFor.map { lastRevision.advanced(by:$0) } ?? .now)
    }
}
#endif
