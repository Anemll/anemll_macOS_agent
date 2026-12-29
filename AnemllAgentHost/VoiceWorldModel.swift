import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Persistent, event-updated, in-memory mental model of macOS UI state across
/// displays, Spaces, running apps, windows, tabs, menus, and lazy OCR anchors.
/// Stores zero AXUIElement handles, raw screenshots, field values or disk files.
/// Retained off-Space/cached state is strictly for discovery and reasoning,
/// never action authority.
struct DesktopWorldModel: Sendable {
    struct DisplayNode: Equatable, Sendable {
        let id: CGDirectDisplayID
        let frame: CGRect
        let isMain: Bool
        let position: String // "main", "left", "right", "above", "below"
    }

    enum AppProfile: String, Equatable, Sendable {
        case browser
        case sidebar
        case terminal
        case electron
        case native

        static func classify(bundleID: String?, name: String) -> Self {
            let id = (bundleID ?? "").lowercased()
            let lower = name.lowercased()
            if ["com.apple.safari", "com.google.chrome", "company.thebrowser.browser",
                "org.mozilla.firefox", "com.brave.browser", "com.microsoft.edgemac"].contains(id) ||
                ["safari", "google chrome", "arc", "firefox", "brave browser", "microsoft edge"].contains(lower) {
                return .browser
            }
            if ["com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
                "org.wezfurlong.wezterm", "dev.warp.warp-stable", "net.kovidgoyal.kitty",
                "org.alacritty"].contains(id) || ["terminal", "iterm2", "iterm", "ghostty", "rex", "herdr"].contains(lower) {
                return .terminal
            }
            if ["com.apple.mail", "com.apple.finder", "com.apple.notes", "com.apple.reminders",
                "com.apple.mobilesms", "com.apple.music", "com.apple.ical",
                "com.apple.systempreferences"].contains(id) {
                return .sidebar
            }
            if ["com.microsoft.vscode", "com.todesktop.230313mzl4w4u92", "com.tinyspeck.slackmacgap",
                "com.hnc.discord", "notion.id", "md.obsidian", "com.linear",
                "com.spotify.client"].contains(id) ||
                ["visual studio code", "cursor", "slack", "discord", "notion", "obsidian"].contains(lower) {
                return .electron
            }
            return .native
        }
    }

    enum WindowPlacement: Equatable, Sendable {
        case currentSpace(zOrder: Int)
        case minimized
        case otherSpace

        var isOnCurrentSpace: Bool {
            if case .currentSpace = self { return true }
            return false
        }
    }

    enum WindowVisibility: String, Equatable, Sendable {
        case fullyVisible = "visible"
        case partlyCovered = "partly covered"
        case covered = "covered"
        case minimized = "minimized"
        case otherSpace = "another Space"

        var isVisibleToUser: Bool {
            self == .fullyVisible || self == .partlyCovered
        }
    }

    enum Freshness: String, Equatable, Sendable {
        case live
        case remembered
        case unknown
    }

    struct TabSummary: Equatable, Sendable {
        let titles: [String]
        let activeIndex: Int?
        let partial: Bool
        let observedEpoch: UInt64
        var observedAt: ContinuousClock.Instant = .now
        var uninterrupted = true
    }

    struct ControlSummary: Equatable, Sendable {
        let count: Int
        let reasons: [String]
        let observedEpoch: UInt64
        var observedAt: ContinuousClock.Instant = .now
        var uninterrupted = true
    }

    struct OCRAnchor: Equatable, Sendable {
        let text: String
        let x: Int
        let y: Int
        let w: Int
        let confidence: Float

        init(text: String, x: Int, y: Int, w: Int = 0, confidence: Float) {
            self.text = text
            self.x = x
            self.y = y
            self.w = w
            self.confidence = confidence
        }
    }

    struct WindowNode: Equatable, Sendable {
        let id: CGWindowID
        let pid: pid_t
        var appName: String
        var title: String
        var bounds: CGRect
        var displayID: CGDirectDisplayID?
        var displayPosition: String?
        var placement: WindowPlacement
        var visibility: WindowVisibility
        var exposedFraction: Double
        var freshness: Freshness
        var observationRevision: UInt64
        var lastSeenEpoch: UInt64
        var observedAt: ContinuousClock.Instant
        var tabs: TabSummary?
        var controls: ControlSummary?
        // Time of the last actual observation, independent of layout polling.
        var hasObservation: Bool = false

        mutating func lostView() {
            freshness = hasObservation ? .remembered : .unknown
            tabs?.uninterrupted = false
            controls?.uninterrupted = false
        }

        mutating func observed(epoch:UInt64, revision:UInt64) {
            hasObservation = true
            freshness = .live
            lastSeenEpoch = epoch
            observedAt = .now
            observationRevision = revision
        }

        var canActDirectly: Bool {
            freshness == .live && visibility == .fullyVisible && placement.isOnCurrentSpace
        }

        func isStale(in epoch: UInt64) -> Bool {
            freshness != .live || !visibility.isVisibleToUser || !placement.isOnCurrentSpace || lastSeenEpoch != epoch
        }
        func tabKnowledge(in epoch:UInt64, watched:Bool, now:ContinuousClock.Instant = .now) -> Freshness {
            guard let tabs, !tabs.partial, !tabs.titles.isEmpty,
                  tabs.observedAt.duration(to:now) < .seconds(120) else { return .unknown }
            if watched, tabs.uninterrupted, visibility == .fullyVisible, !isStale(in:epoch), tabs.observedEpoch == epoch,
               tabs.observedAt.duration(to:now) < .milliseconds(350) { return .live }
            return .remembered
        }
    }

    struct AppNode: Equatable, Sendable {
        let pid: pid_t
        var name: String
        var bundleID: String?
        var profile: AppProfile
        var isFrontmost: Bool
        var isHidden: Bool
        var menus: [DesktopDirectory.MenuEntry]
        var menuCoverage: DesktopDirectory.MenuCoverage
        var windows: [CGWindowID: WindowNode]
    }

    struct RawWindow: Equatable, Sendable {
        let id: CGWindowID
        let pid: pid_t
        let appName: String
        let title: String
        let bounds: CGRect
        var isMinimized: Bool = false
    }

    struct EntityRef: Equatable, Sendable {
        let kind: String
        let name: String
        let appName: String
        let windowID: CGWindowID?
        let recordedAt: ContinuousClock.Instant
    }

    enum Diagnosis: String, Equatable, Sendable {
        case offSpaceWindow = "off_space_window"
        case sparseAX = "sparse_ax"
        case crossAppScope = "cross_app_scope"
        case stateUnchanged = "state_unchanged"
        case spaceChanged = "space_changed"
    }

    struct MismatchRecord: Equatable, Sendable {
        let expected: String
        let diagnosis: Diagnosis
        let rebuilt: Bool
        let timestamp: ContinuousClock.Instant
    }

    struct WorkingMemory: Equatable, Sendable {
        var frontWindowID: CGWindowID?
        var frontPID: pid_t?
        var lastMentioned: [EntityRef] = []
        var recentMismatches: [MismatchRecord] = []
    }

    enum WorldMatch: Equatable, Sendable {
        case answer(String)
        case offSpaceWindow(WindowNode)
        case retainedTab(title: String, window: WindowNode, isOffSpace: Bool)
        case ocrMatch(anchor: OCRAnchor, window: WindowNode)
    }

    var revision: UInt64 = 0
    var currentSpaceEpoch: UInt64 = 1
    var displays: [DisplayNode] = []
    var installedApps: [DesktopDirectory.AppEntry] = []
    var apps: [pid_t: AppNode] = [:]
    var terminalTools: [String] = []
    var memory = WorkingMemory()

    var allWindows: [WindowNode] {
        apps.values.flatMap { $0.windows.values }
    }

    var currentSpaceWindows: [WindowNode] {
        allWindows.filter { $0.placement.isOnCurrentSpace }.sorted { lhs, rhs in
            if case .currentSpace(let a) = lhs.placement, case .currentSpace(let b) = rhs.placement {
                return a < b
            }
            return lhs.id < rhs.id
        }
    }

    var visibleWindows: [WindowNode] {
        currentSpaceWindows.filter { $0.visibility.isVisibleToUser }
    }

    var coveredWindows: [WindowNode] {
        currentSpaceWindows.filter { $0.visibility == .covered }
    }

    var offSpaceWindows: [WindowNode] {
        allWindows.filter { !$0.placement.isOnCurrentSpace }.sorted { $0.appName < $1.appName }
    }

    var hiddenWindows: [WindowNode] {
        coveredWindows + offSpaceWindows
    }

    var frontWindow: WindowNode? {
        if let id = memory.frontWindowID, let pid = memory.frontPID,
           let win = apps[pid]?.windows[id], win.placement.isOnCurrentSpace {
            return win
        }
        return currentSpaceWindows.first
    }

    /// Render a compact (~150-250 token) structured mental-model summary
    /// suitable for local reasoning or diagnostics. Never includes field values.
    func compactSummary() -> String {
        var lines = [String]()
        let displayDesc = displays.isEmpty ? "unknown" :
            displays.map { "\($0.position)(\(Int($0.frame.width))x\(Int($0.frame.height)))" }.joined(separator: ", ")
        lines.append("Desktop revision \(currentSpaceEpoch) | Displays: \(displayDesc)")
        if let frontApp = apps.values.first(where: \.isFrontmost) {
            let menuCount = frontApp.menus.filter(\.enabled).count
            let tools = terminalTools.isEmpty ? "" : " | tty: " + terminalTools.prefix(4).joined(separator: ", ")
            let frontWin = frontWindow.flatMap { $0.pid == frontApp.pid ? $0 : nil }
            let freshnessTag = frontWin.map { " [\($0.freshness.rawValue)]" } ?? " [unknown]"
            let winTitle = frontWin?.freshness == .live ? (frontWin?.title ?? "") : ""
            let titlePart = winTitle.isEmpty ? "" : " · \"\(winTitle.prefix(60))\""
            lines.append("Front\(freshnessTag): \(frontApp.name) [\(frontApp.profile.rawValue)]\(titlePart) | menus: \(menuCount)\(tools)")
        }
        let current = currentSpaceWindows
        if !current.isEmpty {
            lines.append("Current Space windows (\(current.count)):")
            for win in current.prefix(6) {
                let disp = win.displayPosition.map { " [\($0)]" } ?? ""
                var tabNote = ""
                if let tabs = win.tabs, !tabs.titles.isEmpty {
                    let active = tabs.activeIndex.flatMap { tabs.titles.indices.contains($0) ? tabs.titles[$0] : nil }
                    let activePart = active.map { ", active: \"\($0.prefix(32))\"" } ?? ""
                    tabNote = " (last seen \(tabs.titles.count) tabs\(activePart))"
                }
                let title = win.title.isEmpty ? "(untitled)" : "\"\(win.title.prefix(50))\""
                lines.append("  - \(win.appName)\(disp) [\(win.freshness.rawValue), \(win.visibility.rawValue)]: \(title)\(tabNote)")
            }
        }
        let off = offSpaceWindows
        if !off.isEmpty {
            lines.append("Other Space / minimized (\(off.count)):")
            for win in off.prefix(5) {
                let title = win.title.isEmpty ? "(untitled)" : "\"\(win.title.prefix(50))\""
                let tabCount = win.tabs.map { " (last seen \($0.titles.count) tabs)" } ?? ""
                lines.append("  - \(win.appName) [\(win.freshness.rawValue), \(win.visibility.rawValue)]: \(title)\(tabCount)")
            }
        }
        if !memory.lastMentioned.isEmpty {
            let refs = memory.lastMentioned.suffix(3).map { "\($0.kind): \($0.name) (\($0.appName))" }.joined(separator: "; ")
            lines.append("Recent refs: \(refs)")
        }
        return lines.joined(separator: "\n")
    }
}

/// Persistent @MainActor owner of DesktopWorldModel with NSWorkspace lifecycle
/// observers, dual CGWindowList Space diffing, and bounded Hop-3 recovery.
@MainActor
final class DesktopWorldStore {
    typealias OCRProvider = @Sendable (CGWindowID, pid_t) async -> [DesktopWorldModel.OCRAnchor]

    private(set) var model = DesktopWorldModel()
    private var observers: [NSObjectProtocol] = []
    private var axObserver: AXObserver?
    private var axObservedPID: pid_t?
    private var axRunLoopSource: CFRunLoopSource?
    private(set) var incrementalAXEvents = 0
    /// Monotonic counter incremented on every live AX notification (including focus/selection
    /// changes) so post-action calm detection knows when the UI has finished updating.
    private(set) var axActivitySeq: UInt64 = 0
    var onIncrementalChange: (() -> Void)?
    var ocrProvider: OCRProvider?

    deinit {
        for token in observers {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        if let source = axRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    private func detachAXObserver() {
        if let source = axRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        axRunLoopSource = nil
        axObserver = nil
        axObservedPID = nil
    }

    /// Subscribes to live incremental Accessibility notifications on the active
    /// foreground app (focus, title, sheet creation, window creation/destruction)
    /// so DesktopWorldModel invalidates affected branches immediately.
    private func attachAXObserver(pid: pid_t) {
        guard AXIsProcessTrusted(), pid > 0, pid != getpid() else { return }
        if axObservedPID == pid, axObserver != nil { return }
        detachAXObserver()
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, refcon in
            guard let refcon else { return }
            let store = Unmanaged<DesktopWorldStore>.fromOpaque(refcon).takeUnretainedValue()
            let name = notification as String
            Task { @MainActor in
                store.handleIncrementalAX(pid: store.axObservedPID ?? 0, notification: name)
            }
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        let appElement = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let notifications: [String] = [
            kAXFocusedWindowChangedNotification,
            kAXTitleChangedNotification,
            kAXSheetCreatedNotification,
            kAXWindowCreatedNotification,
            kAXUIElementDestroyedNotification,
            kAXFocusedUIElementChangedNotification,
            kAXSelectedChildrenChangedNotification,
        ]
        var registered = 0
        for name in notifications {
            if AXObserverAddNotification(observer, appElement, name as CFString, refcon) == .success {
                registered += 1
            }
        }
        guard registered > 0 else { return }
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        axObserver = observer
        axObservedPID = pid
        axRunLoopSource = source
    }

    private func handleIncrementalAX(pid: pid_t, notification: String) {
        guard pid > 0, pid == axObservedPID else { return }
        axActivitySeq &+= 1
        // Focus/selection ticks signal live UI activity for calm-settle detection without
        // forcing a full structural window invalidation on every keystroke or cursor move.
        if notification == kAXFocusedUIElementChangedNotification || notification == kAXSelectedChildrenChangedNotification {
            return
        }
        incrementalAXEvents += 1
        model.revision += 1
        if let winID = model.memory.frontWindowID, model.memory.frontPID == pid {
            invalidateWindow(pid: pid, windowID: winID)
        }
        onIncrementalChange?()
    }

    /// Simulates an incremental AX activity tick (used by unit tests to verify calm-settle timing).
    func noteAXActivity() {
        axActivitySeq &+= 1
    }

    /// Notification-calm post-action settle wait (Skyfall pattern):
    /// - If AX events start arriving on the front app, waits until they go quiet for `minQuietMs`,
    ///   then returns immediately (often ~90–140 ms on native apps instead of a fixed 250–600 ms sleep).
    /// - If no AX events arrive (e.g. opaque canvas or remote screen), returns after `initialWaitMs`.
    /// - Never blocks longer than `maxWaitMs` even on noisy apps.
    func waitForAXCalm(minQuietMs: Int = 90, initialWaitMs: Int = 150, maxWaitMs: Int = 500) async {
        let start = ContinuousClock.now
        let startSeq = axActivitySeq
        var lastSeq = startSeq
        var lastChange = start
        let quiet = Duration.milliseconds(max(10, minQuietMs))
        let initial = Duration.milliseconds(max(10, initialWaitMs))
        let maxWait = Duration.milliseconds(max(initialWaitMs, maxWaitMs))

        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
            let now = ContinuousClock.now
            let seq = axActivitySeq
            if seq != lastSeq {
                lastSeq = seq
                lastChange = now
            }
            if now - start >= maxWait { return }
            if seq != startSeq {
                if now - lastChange >= quiet { return }
            } else if now - start >= initial {
                return
            }
        }
    }

    func startObserving() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.recordSpaceChange() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor in self?.recordActivation(app) }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor in
                if let pid = app?.processIdentifier { self?.removeApp(pid: pid) }
            }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didHideApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor in
                if let pid = app?.processIdentifier { self?.recordHidden(pid:pid) }
            }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didUnhideApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            Task { @MainActor in
                if let pid = app?.processIdentifier { self?.model.apps[pid]?.isHidden = false; self?.model.revision += 1 }
            }
        })
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() {
            attachAXObserver(pid: front.processIdentifier)
        }
    }

    func stopObserving() {
        let center = NSWorkspace.shared.notificationCenter
        for token in observers { center.removeObserver(token) }
        observers.removeAll()
        detachAXObserver()
    }

    func invalidate() {
        model = DesktopWorldModel()
    }

    /// Post-action invalidation: marks a window unknown and clears cached
    /// sub-models until a fresh observation confirms the post-action state.
    func invalidateWindow(pid: pid_t, windowID: CGWindowID) {
        guard var app = model.apps[pid], var win = app.windows[windowID] else { return }
        model.revision += 1
        win.freshness = .unknown
        win.observationRevision = model.revision
        win.tabs = nil
        win.controls = nil
        win.hasObservation = false
        app.windows[windowID] = win
        model.apps[pid] = app
    }

    func recordSpaceChange(now: ContinuousClock.Instant = .now) {
        model.currentSpaceEpoch += 1
        model.revision += 1
        for pid in model.apps.keys {
            guard var app = model.apps[pid] else { continue }
            for wid in app.windows.keys {
                if app.windows[wid]?.placement.isOnCurrentSpace == true {
                    app.windows[wid]?.placement = .otherSpace
                    app.windows[wid]?.visibility = .otherSpace
                    app.windows[wid]?.exposedFraction = 0
                    app.windows[wid]?.lostView()
                }
            }
            model.apps[pid] = app
        }
        recordMismatch(expected: "same_space", diagnosis: .spaceChanged, rebuilt: true, now: now)
    }

    func recordHidden(pid:pid_t) {
        guard var app = model.apps[pid] else { return }
        app.isHidden = true
        model.revision += 1
        for id in app.windows.keys {
            app.windows[id]?.visibility = .covered
            app.windows[id]?.exposedFraction = 0
            app.windows[id]?.observationRevision = model.revision
            app.windows[id]?.lostView()
        }
        model.apps[pid] = app
    }

    func recordActivation(_ app: NSRunningApplication?) {
        guard let app, app.processIdentifier != getpid() else { return }
        let pid = app.processIdentifier
        for key in model.apps.keys {
            model.apps[key]?.isFrontmost = (key == pid)
        }
        model.memory.frontPID = pid
        model.revision += 1
        if !observers.isEmpty {
            attachAXObserver(pid: pid)
        }
    }

    func removeApp(pid: pid_t) {
        if axObservedPID == pid { detachAXObserver() }
        model.apps.removeValue(forKey: pid)
        model.revision += 1
    }

    func recordTabs(pid: pid_t, windowID: CGWindowID, titles: [String], activeIndex: Int?, partial: Bool) {
        guard var app = model.apps[pid], var win = app.windows[windowID] else { return }
        guard win.visibility.isVisibleToUser, !app.isHidden, !partial, !titles.isEmpty else { return }
        win.observed(epoch:model.currentSpaceEpoch,revision:model.revision+1)
        win.tabs = DesktopWorldModel.TabSummary(
            titles: titles, activeIndex: activeIndex, partial: partial, observedEpoch: model.currentSpaceEpoch
        )
        app.windows[windowID] = win
        model.apps[pid] = app
        model.revision += 1
    }

    func recordControls(pid: pid_t, windowID: CGWindowID, count: Int, reasons: [String]) {
        guard var app = model.apps[pid], var win = app.windows[windowID] else { return }
        guard win.visibility.isVisibleToUser, !app.isHidden else { return }
        if reasons.isEmpty && count > 0 { win.observed(epoch:model.currentSpaceEpoch,revision:model.revision+1) }
        win.controls = DesktopWorldModel.ControlSummary(
            count: count, reasons: reasons, observedEpoch: model.currentSpaceEpoch
        )
        app.windows[windowID] = win
        model.apps[pid] = app
        model.revision += 1
    }

    func recordMenus(pid: pid_t, menus: [DesktopDirectory.MenuEntry], coverage: DesktopDirectory.MenuCoverage = .complete) {
        guard var app = model.apps[pid], !menus.isEmpty else { return }
        app.menus = menus
        app.menuCoverage = coverage
        model.apps[pid] = app
        model.revision += 1
    }

    /// Updates minimized vs other-Space placement for off-screen windows when AXMinimized
    /// is queried on demand, keeping covered/visible windows untouched.
    func applyMinimizedHints(_ minimizedBoundsByPID: [pid_t: [CGRect]]) {
        guard !minimizedBoundsByPID.isEmpty else { return }
        var changed = false
        for (pid, minFrames) in minimizedBoundsByPID {
            guard !minFrames.isEmpty, var app = model.apps[pid] else { continue }
            for wid in app.windows.keys {
                guard var win = app.windows[wid], !win.placement.isOnCurrentSpace else { continue }
                let matchesMin = minFrames.contains { mf in
                    abs(mf.origin.x - win.bounds.origin.x) <= 4 &&
                    abs(mf.origin.y - win.bounds.origin.y) <= 4 &&
                    abs(mf.size.width - win.bounds.size.width) <= 4 &&
                    abs(mf.size.height - win.bounds.size.height) <= 4
                }
                if matchesMin && win.visibility != .minimized {
                    win.placement = .minimized
                    win.visibility = .minimized
                    app.windows[wid] = win
                    changed = true
                }
            }
            model.apps[pid] = app
        }
        if changed { model.revision += 1 }
    }

    func recordMention(kind: String, name: String, appName: String, windowID: CGWindowID? = nil,
                       now: ContinuousClock.Instant = .now) {
        let cutoff = now - .seconds(120)
        model.memory.lastMentioned.removeAll { $0.recordedAt < cutoff }
        model.memory.lastMentioned.append(.init(kind: kind, name: name, appName: appName,
                                                windowID: windowID, recordedAt: now))
        if model.memory.lastMentioned.count > 12 {
            model.memory.lastMentioned.removeFirst(model.memory.lastMentioned.count - 12)
        }
    }

    func recordMismatch(expected: String, diagnosis: DesktopWorldModel.Diagnosis, rebuilt: Bool,
                        now: ContinuousClock.Instant = .now) {
        let cutoff = now - .seconds(120)
        model.memory.recentMismatches.removeAll { $0.timestamp < cutoff }
        model.memory.recentMismatches.append(.init(expected: expected, diagnosis: diagnosis,
                                                   rebuilt: rebuilt, timestamp: now))
        if model.memory.recentMismatches.count > 16 {
            model.memory.recentMismatches.removeFirst(model.memory.recentMismatches.count - 16)
        }
        CCTrace.event("world.mismatch", ["rebuilt": rebuilt ? 1 : 0, "epoch": Int(model.currentSpaceEpoch)])
    }

    /// Pure, deterministic display classification from screen frames.
    static func classifyDisplays(_ screens: [(id: CGDirectDisplayID, frame: CGRect, isMain: Bool)]) -> [DesktopWorldModel.DisplayNode] {
        guard let main = screens.first(where: \.isMain) ?? screens.first else { return [] }
        return screens.map { s in
            let pos: String
            if s.id == main.id {
                pos = "main"
            } else {
                let dx = s.frame.midX - main.frame.midX
                let dy = s.frame.midY - main.frame.midY
                if abs(dx) >= abs(dy) {
                    pos = dx < 0 ? "left" : "right"
                } else {
                    pos = dy < 0 ? "above" : "below"
                }
            }
            return DesktopWorldModel.DisplayNode(id: s.id, frame: s.frame, isMain: s.id == main.id, position: pos)
        }
    }

    static func displayFor(bounds: CGRect, in displays: [DesktopWorldModel.DisplayNode]) -> DesktopWorldModel.DisplayNode? {
        guard !displays.isEmpty else { return nil }
        var best: (node: DesktopWorldModel.DisplayNode, area: CGFloat)?
        for d in displays {
            let inter = bounds.intersection(d.frame)
            guard !inter.isEmpty else { continue }
            let area = inter.width * inter.height
            if best == nil || area > best!.area { best = (d, area) }
        }
        return best?.node ?? displays.first(where: \.isMain)
    }

    /// Dual CGWindowList reconciliation: diffs current-Space on-screen windows
    /// against all-Space windows while preserving retained per-window tabs,
    /// and control observations as history only across Space switches.
    func reconcile(
        onScreen: [DesktopWorldModel.RawWindow],
        all: [DesktopWorldModel.RawWindow],
        displays: [DesktopWorldModel.DisplayNode],
        runningApps: [(pid: pid_t, name: String, bundleID: String?, isHidden: Bool)],
        frontPID: pid_t?,
        installedApps: [DesktopDirectory.AppEntry],
        terminalTools: [String],
        frontMenus: ([DesktopDirectory.MenuEntry], DesktopDirectory.MenuCoverage)? = nil,
        now: ContinuousClock.Instant = .now
    ) {
        model.displays = displays
        model.installedApps = installedApps
        model.terminalTools = terminalTools

        var onScreenOrder = [CGWindowID: Int]()
        var onScreenList = [DesktopWorldModel.RawWindow]()
        for w in onScreen {
            if onScreenOrder[w.id] == nil {
                onScreenOrder[w.id] = onScreenList.count
                onScreenList.append(w)
            }
        }

        let runningByPID = Dictionary(uniqueKeysWithValues: runningApps.map { ($0.pid, $0) })
        var nextApps = [pid_t: DesktopWorldModel.AppNode]()

        for info in runningApps {
            let existing = model.apps[info.pid]
            let menus = (info.pid == frontPID ? frontMenus?.0 : nil) ?? existing?.menus ?? []
            let coverage = (info.pid == frontPID ? frontMenus?.1 : nil) ?? existing?.menuCoverage ?? .unavailable("not_front")
            nextApps[info.pid] = DesktopWorldModel.AppNode(
                pid: info.pid,
                name: info.name,
                bundleID: info.bundleID,
                profile: DesktopWorldModel.AppProfile.classify(bundleID: info.bundleID, name: info.name),
                isFrontmost: info.pid == frontPID,
                isHidden: info.isHidden,
                menus: menus,
                menuCoverage: coverage,
                windows: [:]
            )
        }

        var combined = [CGWindowID: DesktopWorldModel.RawWindow]()
        for w in all { combined[w.id] = w }
        for w in onScreen { combined[w.id] = w }

        let nextRevision = model.revision + 1
        for (wid, raw) in combined {
            guard runningByPID[raw.pid] != nil, var appNode = nextApps[raw.pid] else { continue }
            let zOrder = onScreenOrder[wid]
            let isOnCurrent = zOrder != nil
            // Filter out tiny macOS shadow/helper surfaces on other Spaces.
            if !isOnCurrent && (raw.bounds.width < 64 || raw.bounds.height < 48) { continue }
            let placement: DesktopWorldModel.WindowPlacement = isOnCurrent
                ? .currentSpace(zOrder: zOrder!)
                : (raw.isMinimized ? .minimized : .otherSpace)
            let fraction: Double
            let visibility: DesktopWorldModel.WindowVisibility
            if let z = zOrder, !appNode.isHidden {
                let view = DesktopExposure(bounds:raw.bounds,displays:displays.map(\.frame),
                    above:onScreenList.prefix(z).map(\.bounds))
                let area = view.regions.reduce(CGFloat.zero) { $0 + $1.width * $1.height }
                fraction = min(1,Double(area / max(1,raw.bounds.width * raw.bounds.height)))
                switch view.state {
                case .visible: visibility = .fullyVisible
                case .partial: visibility = .partlyCovered
                default: visibility = .covered
                }
            } else {
                fraction = 0
                visibility = isOnCurrent ? .covered : (raw.isMinimized ? .minimized : .otherSpace)
            }
            let prior = model.apps[raw.pid]?.windows[wid]
            let display = Self.displayFor(bounds: raw.bounds, in: displays)
            // A CG listing can refresh position. It cannot refresh the contents
            // of a previously obscured window, even if its title never changed.
            let exposed = visibility == .fullyVisible
            let firstSight = prior == nil && exposed
            let uninterrupted = exposed && prior?.visibility == .fullyVisible &&
                prior?.lastSeenEpoch == model.currentSpaceEpoch && prior?.bounds == raw.bounds &&
                prior?.title == raw.title
            let preservedTitle = exposed ? raw.title : (prior?.title ?? "")
            var winNode = DesktopWorldModel.WindowNode(
                id: wid,
                pid: raw.pid,
                appName: raw.appName,
                title: preservedTitle,
                bounds: raw.bounds,
                displayID: display?.id,
                displayPosition: display?.position,
                placement: placement,
                visibility: visibility,
                exposedFraction: fraction,
                freshness: firstSight ? .live : prior?.freshness ?? .unknown,
                observationRevision: prior?.observationRevision ?? nextRevision,
                lastSeenEpoch: prior?.lastSeenEpoch ?? model.currentSpaceEpoch,
                observedAt: prior?.observedAt ?? now,
                tabs: prior?.tabs.flatMap { $0.observedAt.duration(to:now) < .seconds(120) ? $0 : nil },
                controls: prior?.controls.flatMap { $0.observedAt.duration(to:now) < .seconds(120) ? $0 : nil },
                hasObservation: firstSight || prior?.hasObservation == true
            )
            if !firstSight && !uninterrupted {
                winNode.lostView()
                if prior?.visibility != visibility || prior?.bounds != raw.bounds || prior?.title != preservedTitle {
                    winNode.observationRevision = nextRevision
                }
            }
            appNode.windows[wid] = winNode
            nextApps[raw.pid] = appNode
        }

        model.apps = nextApps
        model.memory.frontPID = frontPID
        if let frontPID {
            let candidates = nextApps[frontPID]?.windows.values
                .filter({ $0.placement.isOnCurrentSpace })
                .sorted(by: {
                    if case .currentSpace(let a) = $0.placement, case .currentSpace(let b) = $1.placement { return a < b }
                    return $0.id < $1.id
                }) ?? []
            // Prefer real content windows over thin AppKit full-screen toolbar strips.
            let contentFront = candidates.first(where: { $0.bounds.width >= 100 && $0.bounds.height >= 100 })
            model.memory.frontWindowID = (contentFront ?? candidates.first)?.id
        } else {
            model.memory.frontWindowID = model.currentSpaceWindows.first?.id
        }
        model.revision = nextRevision
    }

    nonisolated private static func readRawWindows(options: CGWindowListOption, excluding selfPID: pid_t = getpid()) -> [DesktopWorldModel.RawWindow] {
        let raw = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        var result = [DesktopWorldModel.RawWindow]()
        for row in raw {
            guard row[kCGWindowLayer as String] as? Int == 0,
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let widNum = row[kCGWindowNumber as String] as? Int,
                  let wid = CGWindowID(exactly: widNum),
                  let rawPID = row[kCGWindowOwnerPID as String] as? Int, let ownerPID = pid_t(exactly:rawPID),
                  ownerPID != selfPID,
                  let appName = row[kCGWindowOwnerName as String] as? String, !appName.isEmpty,
                  let boundsDict = row[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  bounds.width > 0, bounds.height > 0 else { continue }
            let title = (row[kCGWindowName as String] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // Exclude invisible AppKit NSToolbarFullScreenWindow / menu-bar shims (e.g. Y=-23, H=52)
            // that sit at layer=0 above full-screen windows like Screen Sharing.
            if title.isEmpty && bounds.height <= 64 && bounds.maxY <= 40 { continue }
            result.append(.init(id: wid, pid: ownerPID, appName: appName, title: title, bounds: bounds))
        }
        return result
    }

    /// Lightweight refresh between requests. No menu traversal, process
    /// enumeration, screenshot, model call or terminal read.
    func refreshLayout() {
        let running = NSWorkspace.shared.runningApplications.compactMap { app -> (pid_t,String,String?,Bool)? in
            guard !app.isTerminated, app.activationPolicy == .regular, app.processIdentifier != getpid(),
                  let name = app.localizedName else { return nil }
            return (app.processIdentifier,name,app.bundleIdentifier,app.isHidden)
        }
        let screens = NSScreen.screens.compactMap { screen -> (CGDirectDisplayID,CGRect,Bool)? in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let id = num.uint32Value
            return (id,CGDisplayBounds(id),id == CGMainDisplayID())
        }
        reconcile(onScreen:Self.readRawWindows(options:[.optionOnScreenOnly,.excludeDesktopElements]),
                  all:Self.readRawWindows(options:[.optionAll,.excludeDesktopElements]),
                  displays:Self.classifyDisplays(screens),runningApps:running,
                  frontPID:VoiceActions.foregroundApplication()?.processIdentifier,
                  installedApps:model.installedApps,terminalTools:model.terminalTools)
    }

    /// Refresh live displays, apps, dual-CGWindowList Spaces, and active menu bar.
    func refreshLive(includeMenus: Bool = true) async -> DesktopWorldModel {
        let front = VoiceActions.foregroundApplication()
        let frontPID = front?.processIdentifier
        let running: [(pid: pid_t, name: String, bundleID: String?, isHidden: Bool)] =
            NSWorkspace.shared.runningApplications
                .filter { !$0.isTerminated && $0.activationPolicy == .regular && $0.processIdentifier != getpid() }
                .compactMap { app in
                    guard let name = app.localizedName, !name.isEmpty else { return nil }
                    return (app.processIdentifier, name, app.bundleIdentifier, app.isHidden)
                }
        let mainDisplayID = CGMainDisplayID()
        let rawScreens: [(id: CGDirectDisplayID, frame: CGRect, isMain: Bool)] = NSScreen.screens.compactMap { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let id = CGDirectDisplayID(num.uint32Value)
            return (id, CGDisplayBounds(id), id == mainDisplayID)
        }
        let displays = Self.classifyDisplays(rawScreens)

        let collected = await Task.detached(priority: .userInitiated) {
            let onScreen = Self.readRawWindows(options: [.optionOnScreenOnly, .excludeDesktopElements])
            let all = Self.readRawWindows(options: [.optionAll, .excludeDesktopElements])
            let apps = DesktopDirectory.installedApps()
            let tools = SpeechScene.terminalTools()
            let menus: ([DesktopDirectory.MenuEntry], DesktopDirectory.MenuCoverage)? = {
                guard includeMenus, let frontPID else { return nil }
                return DesktopDirectory.readMenuBar(pid: frontPID)
            }()
            return (onScreen, all, apps, tools, menus)
        }.value

        reconcile(
            onScreen: collected.0,
            all: collected.1,
            displays: displays,
            runningApps: running,
            frontPID: frontPID,
            installedApps: collected.2,
            terminalTools: collected.3,
            frontMenus: collected.4
        )
        return model
    }

    /// Hop-3 World Model resolution & mismatch-driven rebuild:
    /// 1. Multi-display queries ("What's on my right display?", "What displays are connected?")
    /// 2. Off-Space / minimized windows ("Where is Mail?" when on another Space)
    /// 3. Cross-app & retained off-Space tab discovery (never acts on stale handles)
    /// 4. Sparse AX triggers a fresh visible-pixel read for this turn only.
    func resolveHop3(_ text: String, allowOCR: Bool = true) async -> DesktopWorldModel.WorldMatch? {
        guard VoiceCommand.usableText(text), !VoiceCommand.isDictation(text),
              !VoiceCommand.isMute(text) else { return nil }
        let normalized = VoiceEndpoint.words(text)
        let words = Set(normalized.split(separator: " "))
        guard !words.isEmpty else { return nil }
        let negations: Set<Substring> = ["not", "no", "never", "don", "dont", "without", "avoid", "cancel", "stop", "except"]
        guard words.isDisjoint(with: negations) else { return nil }

        // 1. Multi-display queries.
        if let displayAnswer = answerDisplayQuery(normalized, words: words) {
            return .answer(displayAnswer)
        }

        // 2. Off-Space / minimized window discovery ("Where is Mail?", "Find Q3 Report").
        if let offWin = matchOffSpaceWindow(normalized) {
            recordMismatch(expected: "window_on_current_space", diagnosis: .offSpaceWindow, rebuilt: true)
            recordMention(kind: "window", name: offWin.title.isEmpty ? offWin.appName : offWin.title,
                          appName: offWin.appName, windowID: offWin.id)
            return .offSpaceWindow(offWin)
        }

        // 3. Cross-app & retained off-Space tab lookup.
        if let tabHit = matchRetainedTab(normalized, words: words) {
            recordMismatch(expected: "tab_in_front_window", diagnosis: .crossAppScope, rebuilt: true)
            return tabHit
        }

        // 4. Sparse-AX -> lazy on-demand single-frame Window OCR rebuild.
        if allowOCR, let ocrMatch = await rebuildWithOCR(normalized) {
            return ocrMatch
        }

        return nil
    }

    func answerDisplayQuery(_ normalized: String, words: Set<Substring>) -> String? {
        guard !words.isDisjoint(with: ["display", "displays", "monitor", "monitors", "screen", "screens"]) else {
            return nil
        }
        if normalized.range(of: #"\b(?:what|which|how many|list|show me) (?:all |the |my )?(?:connected |external )?(?:displays?|monitors?|screens?)(?: are connected| are there| do i have| am i using| right now| are attached)?$"#, options: .regularExpression) != nil {
            guard !model.displays.isEmpty else { return "No displays detected." }
            let list = model.displays.map { "\($0.position) (\(Int($0.frame.width))×\(Int($0.frame.height)))" }
                .joined(separator: ", ")
            return "\(model.displays.count) \(model.displays.count == 1 ? "display" : "displays"): \(list)."
        }
        guard normalized.range(of:#"\b(?:left|right|above|below|main|other) (?:display|monitor|screen)\b"#,options:.regularExpression) != nil else { return nil }
        for pos in ["left", "right", "above", "below", "main", "other"] {
            guard words.contains(Substring(pos)) else { continue }
            let targetDisplays = pos == "other"
                ? model.displays.filter { !$0.isMain }
                : model.displays.filter { $0.position == pos }
            guard !targetDisplays.isEmpty else {
                return pos == "other" ? "Only one display is connected." : "No \(pos) display is connected."
            }
            let targetIDs = Set(targetDisplays.map(\.id))
            let wins = model.visibleWindows.filter { $0.displayID.map(targetIDs.contains) == true }
            guard !wins.isEmpty else {
                return "No visible windows on the \(pos) display on this Space."
            }
            let summary = wins.prefix(5).map { w in
                w.title.isEmpty || w.freshness != .live ? w.appName : "\(w.appName): \(w.title)"
            }.joined(separator: "; ")
            return "On the \(pos) display (\(wins.count)): \(summary)."
        }
        return nil
    }

    private func matchOffSpaceWindow(_ normalized: String) -> DesktopWorldModel.WindowNode? {
        let hidden = model.hiddenWindows
        guard !hidden.isEmpty else { return nil }
        let drop: Set<Substring> = ["where", "is", "are", "find", "locate", "show", "me", "the", "my",
                                    "a", "an", "window", "app", "application", "switch", "to", "go",
                                    "open", "bring", "up", "other", "space", "please"]
        let queryTokens = normalized.split(separator: " ").filter { !drop.contains($0) }
        guard !queryTokens.isEmpty else { return nil }
        let query = queryTokens.joined(separator: " ")
        guard query.count >= 3 else { return nil }

        // Exact app name or alias match on covered, minimized, or off-Space windows.
        let resolvedApp = DesktopDirectory.resolveApp(query, in: model.installedApps)
        let appMatches = hidden.filter { win in
            VoiceEndpoint.words(win.appName) == query ||
            (resolvedApp != nil && VoiceEndpoint.words(win.appName) == VoiceEndpoint.words(resolvedApp!.name))
        }
        if appMatches.count == 1 { return appMatches[0] }
        if appMatches.count > 1, let titled = appMatches.first(where: { !$0.title.isEmpty }) { return titled }

        // Title token subset match across covered/minimized/off-Space windows.
        let qSet = Set(queryTokens)
        let titleMatches = hidden.filter { win in
            guard !win.title.isEmpty else { return false }
            let words = Set(VoiceEndpoint.words(win.title + " " + win.appName).split(separator: " "))
            let tWords = Set(VoiceEndpoint.words(win.title).split(separator: " "))
            return qSet.isSubset(of: words) && !qSet.isDisjoint(with: tWords)
        }
        return titleMatches.count == 1 ? titleMatches[0] : nil
    }

    private func matchRetainedTab(_ normalized: String, words: Set<Substring>) -> DesktopWorldModel.WorldMatch? {
        guard !words.isDisjoint(with: ["tab", "tabs"]) else { return nil }
        let drop: Set<Substring> = ["where", "is", "are", "find", "locate", "show", "me", "switch", "go",
                                    "select", "open", "the", "my", "a", "an", "tab", "tabs", "in", "on",
                                    "named", "called", "which", "please"]
        let queryTokens = normalized.split(separator: " ").filter { !drop.contains($0) }
        guard !queryTokens.isEmpty else { return nil }
        let qSet = Set(queryTokens)

        // Search non-front current-Space windows first, then off-Space windows.
        let frontID = model.frontWindow?.id
        let ordered = model.currentSpaceWindows.filter { $0.id != frontID } + model.offSpaceWindows
        var hits = [(title: String, window: DesktopWorldModel.WindowNode)]()
        for win in ordered {
            guard win.tabKnowledge(in:model.currentSpaceEpoch,watched:false) != .unknown, let tabs = win.tabs else { continue }
            for title in tabs.titles {
                let tWords = Set(VoiceEndpoint.words(title + " " + win.appName).split(separator: " "))
                let titleOnly = Set(VoiceEndpoint.words(title).split(separator: " "))
                if qSet.isSubset(of: tWords) && !qSet.isDisjoint(with: titleOnly) {
                    hits.append((title, win))
                }
            }
        }
        guard hits.count == 1, let match = hits.first else { return nil }
        return .retainedTab(title: match.title, window: match.window, isOffSpace: !match.window.placement.isOnCurrentSpace)
    }

    private func rebuildWithOCR(_ normalized: String) async -> DesktopWorldModel.WorldMatch? {
        guard let ocrProvider, let front = model.frontWindow,
              front.visibility == .fullyVisible, let appNode = model.apps[front.pid],
              !appNode.isHidden, appNode.isFrontmost, var winNode = appNode.windows[front.id] else { return nil }
        let sparse = appNode.profile == .electron ||
            winNode.controls?.uninterrupted != true ||
            (winNode.controls?.count ?? 0) <= 3 ||
            !(winNode.controls?.reasons.isEmpty ?? true)
        guard sparse else { return nil }

        // Even a stationary front window can scroll or replace its contents.
        // Never use an earlier OCR result as evidence for the current turn.
        let epoch = model.currentSpaceEpoch
        let anchors = await ocrProvider(winNode.id, winNode.pid)
        guard !Task.isCancelled, epoch == model.currentSpaceEpoch,
              model.frontWindow == front, model.memory.frontPID == front.pid else { return nil }
        recordMismatch(expected:"ax_controls_sufficient",diagnosis:.sparseAX,rebuilt:!anchors.isEmpty)
        guard !anchors.isEmpty else { return nil }
        winNode.observed(epoch:epoch,revision:model.revision+1)
        model.apps[front.pid]?.windows[front.id] = winNode
        model.revision += 1

        let drop: Set<Substring> = ["click", "press", "select", "open", "show", "find", "locate", "tap",
                                    "hit", "the", "a", "an", "my", "this", "button", "link", "item",
                                    "please", "where", "is", "can", "you", "see"]
        let queryTokens = normalized.split(separator: " ").filter { !drop.contains($0) }
        guard !queryTokens.isEmpty else { return nil }
        let query = queryTokens.joined(separator: " ")
        guard query.count >= 3 else { return nil }

        // Exact normalized match first, then unique token-subset match.
        let exact = anchors.filter { $0.confidence >= 0.4 && VoiceEndpoint.words($0.text) == query }
        if exact.count == 1 { return .ocrMatch(anchor: exact[0], window: winNode) }
        guard queryTokens.count >= 2 || query.count >= 5 else { return nil }
        let qSet = Set(queryTokens)
        let matches = anchors.filter { anchor in
            guard anchor.confidence >= 0.4 else { return false }
            let aWords = Set(VoiceEndpoint.words(anchor.text).split(separator: " "))
            return qSet.isSubset(of: aWords)
        }
        guard matches.count == 1 else { return nil }
        return .ocrMatch(anchor: matches[0], window: winNode)
    }

    static func formatMatch(_ match: DesktopWorldModel.WorldMatch) -> String {
        switch match {
        case .answer(let text):
            return text
        case .offSpaceWindow(let win):
            let name = win.title.isEmpty ? win.appName : "“\(win.title)” in \(win.appName)"
            if !win.hasObservation {
                let location = win.visibility == .covered ? "covered by another window" :
                    (win.visibility == .minimized ? "minimized" : "off screen, possibly minimized or on another Space")
                return "\(win.appName) is \(location). I haven’t seen its contents."
            }
            switch win.visibility {
            case .covered:
                return "Last I saw, \(name) was covered by another window. Say “Open \(win.appName)” to bring it into view and refresh."
            case .minimized:
                return "Last I saw, \(name) was minimized. Say “Open \(win.appName)” to restore it and refresh."
            default:
                return "Last I saw, \(name) was on another Space. Say “Open \(win.appName)” to switch to it and refresh."
            }
        case .retainedTab(let title, let win, let isOffSpace):
            let loc: String
            let action: String
            switch win.visibility {
            case .covered:
                loc = "(covered by another window)"
                action = "bring it into view and refresh"
            case .minimized:
                loc = "(minimized)"
                action = "restore it and refresh"
            case .otherSpace:
                loc = "(on another Space)"
                action = "switch to it and refresh"
            case .fullyVisible, .partlyCovered:
                loc = isOffSpace ? "(on another Space)" :
                    (win.displayPosition.map { "(on the \($0) display)" } ?? "(in a background window)")
                action = "bring it into view and refresh"
            }
            let age = max(0,(win.tabs?.observedAt ?? win.observedAt).duration(to:.now).components.seconds)
            return "Last I saw, tab “\(title)” was in \(win.appName) \(loc) · \(age)s ago. Say “Open \(win.appName)” to \(action)."
        case .ocrMatch(let anchor, let win):
            return "Found visible text “\(anchor.text)” in \(win.appName) via OCR. No action taken."
        }
    }
}
