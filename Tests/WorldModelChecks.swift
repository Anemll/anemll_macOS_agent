// Build with -D COMMAND_PANEL_TESTS and AnemllAgentHost/Voice*.swift.
// Verifies DesktopWorldModel / DesktopWorldStore: visibility-first exposure
// (DesktopExposure), 3-state freshness (live / remembered / unknown),
// covered vs minimized vs other-Space transitions, never-seen vs last-seen
// phrasing with timestamps, retained off-Space tabs, fresh per-turn sparse-AX
// Window OCR rebuild, post-action invalidation, and VoiceControl Hop-3 routing.
// No live AX, WindowServer or actions.
import CoreGraphics
import Foundation

@main @MainActor
struct WorldModelChecks {
    static func wait(_ until: () -> Bool, line: UInt = #line) async throws {
        for _ in 0..<400 {
            if until() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("Timed out waiting for world model route", line: line)
    }

    static func main() async throws {
        let store = DesktopWorldStore()
        let displays = DesktopWorldStore.classifyDisplays([
            (id: 1, frame: CGRect(x: 0, y: 0, width: 1728, height: 1117), isMain: true),
            (id: 2, frame: CGRect(x: 1728, y: 0, width: 2560, height: 1440), isMain: false),
        ])
        precondition(displays.count == 2 && displays[0].position == "main" && displays[1].position == "right")

        let installedApps: [DesktopDirectory.AppEntry] = [
            .init(name: "Safari", url: URL(fileURLWithPath: "/Applications/Safari.app"),
                  bundleID: "com.apple.Safari", aliases: DesktopDirectory.aliases(for: "Safari")),
            .init(name: "Mail", url: URL(fileURLWithPath: "/System/Applications/Mail.app"),
                  bundleID: "com.apple.mail", aliases: DesktopDirectory.aliases(for: "Mail")),
            .init(name: "Notes", url: URL(fileURLWithPath: "/System/Applications/Notes.app"),
                  bundleID: "com.apple.Notes", aliases: DesktopDirectory.aliases(for: "Notes")),
            .init(name: "Visual Studio Code", url: URL(fileURLWithPath: "/Applications/Visual Studio Code.app"),
                  bundleID: "com.microsoft.VSCode", aliases: DesktopDirectory.aliases(for: "Visual Studio Code")),
            .init(name: "Terminal", url: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"),
                  bundleID: "com.apple.Terminal", aliases: DesktopDirectory.aliases(for: "Terminal")),
        ]
        let running: [(pid: pid_t, name: String, bundleID: String?, isHidden: Bool)] = [
            (101, "Safari", "com.apple.Safari", false),
            (202, "Terminal", "com.apple.Terminal", false),
            (303, "Mail", "com.apple.mail", false),
            (404, "Visual Studio Code", "com.microsoft.VSCode", false),
            (505, "Notes", "com.apple.Notes", false),
        ]

        let safariWin = DesktopWorldModel.RawWindow(id: 1001, pid: 101, appName: "Safari",
                                                    title: "Forge Research — Safari",
                                                    bounds: CGRect(x: 1800, y: 40, width: 1400, height: 900))
        let termWin = DesktopWorldModel.RawWindow(id: 2001, pid: 202, appName: "Terminal",
                                                  title: "zsh — mactop",
                                                  bounds: CGRect(x: 40, y: 40, width: 900, height: 700))
        let notesWin = DesktopWorldModel.RawWindow(id: 5001, pid: 505, appName: "Notes",
                                                   title: "Sprint Notes",
                                                   bounds: CGRect(x: 100, y: 100, width: 600, height: 500))
        let mailWin = DesktopWorldModel.RawWindow(id: 3001, pid: 303, appName: "Mail",
                                                  title: "Inbox (2 unread)",
                                                  bounds: CGRect(x: 100, y: 100, width: 1100, height: 800))
        let dummyShadow = DesktopWorldModel.RawWindow(id: 3002, pid: 303, appName: "Mail",
                                                      title: "", bounds: CGRect(x: 0, y: 0, width: 20, height: 20))
        let vscodeWin = DesktopWorldModel.RawWindow(id: 4001, pid: 404, appName: "Visual Studio Code",
                                                    title: "macOS_agent",
                                                    bounds: CGRect(x: 80, y: 60, width: 1400, height: 900),
                                                    isMinimized: true)

        // 1. Initial Space: Notes is in front (fully visible), Safari on right display (fully visible),
        // Terminal partly behind Notes; Mail (never seen, off-Space) & VS Code (never seen, minimized).
        store.reconcile(
            onScreen: [notesWin, termWin, safariWin],
            all: [notesWin, termWin, safariWin, mailWin, dummyShadow, vscodeWin],
            displays: displays,
            runningApps: running,
            frontPID: 505,
            installedApps: installedApps,
            terminalTools: ["mactop"]
        )
        precondition(store.model.apps[505]?.windows[5001]?.visibility == .fullyVisible)
        precondition(store.model.apps[505]?.windows[5001]?.freshness == .live)
        precondition(store.model.apps[505]?.windows[5001]?.canActDirectly == true)
        precondition(store.model.apps[101]?.windows[1001]?.displayPosition == "right")
        precondition(store.model.apps[101]?.windows[1001]?.visibility == .fullyVisible)
        precondition(store.model.apps[101]?.windows[1001]?.freshness == .live)
        // Never-seen off-Space / minimized windows are strictly .unknown (never fabricated as remembered).
        precondition(store.model.apps[303]?.windows[3001]?.placement == .otherSpace)
        precondition(store.model.apps[303]?.windows[3001]?.visibility == .otherSpace)
        precondition(store.model.apps[303]?.windows[3001]?.freshness == .unknown)
        precondition(store.model.apps[303]?.windows[3001]?.canActDirectly == false)
        precondition(store.model.apps[404]?.windows[4001]?.placement == .minimized)
        precondition(store.model.apps[404]?.windows[4001]?.visibility == .minimized)
        precondition(store.model.apps[404]?.windows[4001]?.freshness == .unknown)
        precondition(store.model.apps[404]?.profile == .electron)

        // Never-seen Mail window says "I haven't seen its contents."
        if case .offSpaceWindow(let win) = await store.resolveHop3("Where is Mail?") {
            let reply = DesktopWorldStore.formatMatch(.offSpaceWindow(win))
            precondition(win.appName == "Mail" && reply.contains("haven’t seen its contents"), reply)
        } else { preconditionFailure("Expected off-Space Mail window") }

        // 2. Bring Terminal in front of Notes (Notes is now 100% covered on the same Space).
        // Because Notes was previously seen in view, it drops from .live to .remembered (not directly actionable).
        store.reconcile(
            onScreen: [termWin, notesWin, safariWin],
            all: [termWin, notesWin, safariWin, mailWin, dummyShadow, vscodeWin],
            displays: displays,
            runningApps: running,
            frontPID: 202,
            installedApps: installedApps,
            terminalTools: ["mactop"]
        )
        precondition(store.model.currentSpaceWindows.count == 3)
        precondition(store.model.visibleWindows.count == 2)
        precondition(store.model.coveredWindows.count == 1)
        precondition(store.model.offSpaceWindows.count == 2, "Tiny dummy helper must be filtered out")
        precondition(store.model.apps[505]?.windows[5001]?.visibility == .covered)
        precondition(store.model.apps[505]?.windows[5001]?.freshness == .remembered)
        precondition(store.model.apps[505]?.windows[5001]?.canActDirectly == false)

        // Multi-display queries report only windows actually visible to the user.
        if case .answer(let d1) = await store.resolveHop3("What displays are connected?") {
            precondition(d1.contains("2 displays") && d1.contains("main") && d1.contains("right"), d1)
        } else { preconditionFailure("Expected display list answer") }

        if case .answer(let dMain) = await store.resolveHop3("What is on my main display?") {
            precondition(dMain.contains("Terminal") && !dMain.contains("Notes"), dMain)
        } else { preconditionFailure("Expected main-display visible window answer") }

        if case .answer(let dRight) = await store.resolveHop3("What is on my right display?") {
            precondition(dRight.contains("Safari") && dRight.contains("Forge Research"), dRight)
        } else { preconditionFailure("Expected right-display window answer") }

        // Covered Notes window (previously seen) reports "Last I saw ... covered by another window".
        if case .offSpaceWindow(let win) = await store.resolveHop3("Where is Notes?") {
            let reply = DesktopWorldStore.formatMatch(.offSpaceWindow(win))
            precondition(win.appName == "Notes" && reply.contains("Last I saw") &&
                         reply.contains("Sprint Notes") && reply.contains("covered by another window"), reply)
        } else { preconditionFailure("Expected covered Notes window") }

        // 3. Record Safari tabs while Safari is fully visible, then switch Spaces (Safari moves off-Space).
        store.recordTabs(pid: 101, windowID: 1001,
                         titles: ["Forge Research", "Pricing", "Docs", "Inbox", "X"],
                         activeIndex: 0, partial: false)
        store.recordSpaceChange()
        precondition(store.model.currentSpaceEpoch == 2)

        let vscodeLiveWin = DesktopWorldModel.RawWindow(id: 4001, pid: 404, appName: "Visual Studio Code",
                                                        title: "macOS_agent",
                                                        bounds: CGRect(x: 80, y: 60, width: 1400, height: 900),
                                                        isMinimized: false)
        store.reconcile(
            onScreen: [vscodeLiveWin],
            all: [vscodeLiveWin, termWin, notesWin, safariWin, mailWin],
            displays: displays,
            runningApps: running,
            frontPID: 404,
            installedApps: installedApps,
            terminalTools: ["mactop"]
        )
        let retainedSafari = store.model.apps[101]?.windows[1001]
        precondition(retainedSafari?.isStale(in: 2) == true)
        precondition(retainedSafari?.freshness == .remembered)
        precondition(retainedSafari?.tabs?.titles.count == 5, "Tabs must survive Space switch as remembered history")
        precondition(retainedSafari?.tabs?.uninterrupted == false)

        // Cross-Space retained tab lookup from VS Code on the new Space.
        if case .retainedTab(let title, let win, let offSpace) = await store.resolveHop3("Find the Pricing tab") {
            let formatted = DesktopWorldStore.formatMatch(.retainedTab(title: title, window: win, isOffSpace: offSpace))
            precondition(title == "Pricing" && win.appName == "Safari" && offSpace &&
                         formatted.contains("Last I saw") && formatted.contains("s ago"), formatted)
        } else { preconditionFailure("Expected retained off-Space Pricing tab match") }

        // 4. Sparse-AX Electron front window -> fresh per-turn Window OCR rebuild (never reuses stale OCR).
        store.recordControls(pid: 404, windowID: 4001, count: 1, reasons: ["ax_read_failed"])
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func inc() { lock.withLock { n += 1 } }
            var value: Int { lock.withLock { n } }
        }
        let ocrCalls = Counter()
        store.ocrProvider = { wid, pid in
            precondition(wid == 4001 && pid == 404)
            ocrCalls.inc()
            return [
                .init(text: "Run and Debug", x: 24, y: 180, confidence: 0.94),
                .init(text: "Extensions", x: 24, y: 220, confidence: 0.92),
                .init(text: "Low Noise", x: 10, y: 10, confidence: 0.20),
            ]
        }
        if case .ocrMatch(let anchor, let win) = await store.resolveHop3("Click Run and Debug", allowOCR: true) {
            precondition(anchor.text == "Run and Debug" && win.appName == "Visual Studio Code")
            precondition(ocrCalls.value == 1)
            precondition(store.model.apps[404]?.windows[4001]?.freshness == .live)
        } else { preconditionFailure("Expected OCR match on sparse Electron window") }

        // Second turn re-runs fresh OCR (never trusts a prior frame as current evidence).
        if case .ocrMatch(let anchor, _) = await store.resolveHop3("Find Extensions", allowOCR: true) {
            precondition(anchor.text == "Extensions" && ocrCalls.value == 2, "Expected fresh OCR on second turn")
        } else { preconditionFailure("Expected fresh OCR match") }

        // Negation must never trigger Hop-3 matches.
        let negated = await store.resolveHop3("Don't click Run and Debug", allowOCR: true)
        precondition(negated == nil)

        // 5. Compact mental-model summary includes displays, front app with freshness, off-Space windows and retained tabs (no fake Space numbers).
        let summary = store.model.compactSummary()
        precondition(!summary.contains("Space #") && summary.contains("Front [live]: Visual Studio Code [electron]") &&
                     summary.contains("Other Space / minimized") && summary.contains("last seen 5 tabs"), summary)

        // Post-action invalidation sets freshness to .unknown and drops cached sub-models.
        store.invalidateWindow(pid: 404, windowID: 4001)
        precondition(store.model.apps[404]?.windows[4001]?.freshness == .unknown)
        precondition(store.model.apps[404]?.windows[4001]?.hasObservation == false)
        precondition(store.model.apps[404]?.windows[4001]?.canActDirectly == false)

        // 6. End-to-end VoiceControl Hop-3 routing (no live actions executed).
        let suite = "world-model-check-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var replies = [String]()
        let voice = VoiceControl(whisper: nil, labelWorker: nil, preferences: defaults, currentEditor: { nil }) { _, _ in
            preconditionFailure("WorldModel Hop-3 must never execute actions")
        }
        voice.worldResolve = { text, isQuestion in
            guard let hit = await store.resolveHop3(text, allowOCR: !isQuestion) else { return nil }
            return DesktopWorldStore.formatMatch(hit)
        }
        voice.showReply = { replies.append($0) }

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

        try await runTyped("What displays are connected?", expect: "2 displays")
        try await runTyped("Where is Mail?", expect: "Mail is off screen")
        try await runTyped("Where is Notes?", expect: "Last I saw, “Sprint Notes” in Notes was on another Space")
        try await runTyped("Find the Pricing tab", expect: "Last I saw, tab “Pricing” was in Safari (on another Space)")
        try await runTyped("Click Run and Debug", expect: "via OCR. No action taken.")

        // 7. Partly-covered visible window accepts recordTabs/recordControls, while covered/off-Space still rejects;
        //    recordMenus persists app menus; applyMinimizedHints distinguishes minimized from otherSpace;
        //    waitForAXCalm returns early once AX notifications settle.
        let halfCoverWin = DesktopWorldModel.RawWindow(id: 6001, pid: 505, appName: "Notes",
                                                       title: "Floating Note",
                                                       bounds: CGRect(x: 1800, y: 40, width: 300, height: 300))
        store.reconcile(
            onScreen: [halfCoverWin, safariWin],
            all: [halfCoverWin, safariWin, mailWin],
            displays: displays,
            runningApps: running,
            frontPID: 101,
            installedApps: installedApps,
            terminalTools: []
        )
        precondition(store.model.apps[101]?.windows[1001]?.visibility == .partlyCovered)
        store.recordTabs(pid: 101, windowID: 1001, titles: ["Docs", "Release Notes"], activeIndex: 1, partial: false)
        precondition(store.model.apps[101]?.windows[1001]?.tabs?.titles == ["Docs", "Release Notes"],
                     "Partly-covered visible window must record tabs for cross-Space retention")
        // Covered / off-Space Mail must still refuse recordTabs (never fabricate visibility).
        store.recordTabs(pid: 303, windowID: 3001, titles: ["Secret"], activeIndex: 0, partial: false)
        precondition(store.model.apps[303]?.windows[3001]?.tabs == nil,
                     "Off-Space window must never accept recordTabs")
        // recordMenus updates active app menu cache.
        store.recordMenus(pid: 101, menus: [.init(title: "New Tab", path: ["File", "New Tab"], enabled: true)])
        precondition(store.model.apps[101]?.menus.count == 1)
        // applyMinimizedHints reclassifies matching off-Space window as .minimized.
        precondition(store.model.apps[303]?.windows[3001]?.visibility == .otherSpace)
        store.applyMinimizedHints([303: [mailWin.bounds]])
        precondition(store.model.apps[303]?.windows[3001]?.visibility == .minimized
                     && store.model.apps[303]?.windows[3001]?.placement == .minimized,
                     "AXMinimized hint must distinguish minimized from another Space")
        // waitForAXCalm settles quickly after a burst of AX activity without waiting maxWaitMs.
        let calmStart = ContinuousClock.now
        let tickTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(25))
            store.noteAXActivity()
            try? await Task.sleep(for: .milliseconds(25))
            store.noteAXActivity()
        }
        await store.waitForAXCalm(minQuietMs: 60, initialWaitMs: 120, maxWaitMs: 400)
        tickTask.cancel()
        let calmElapsed = calmStart.duration(to: .now)
        precondition(calmElapsed >= .milliseconds(90) && calmElapsed < .milliseconds(350),
                     "Expected notification-calm settle between 90ms and 350ms, got \(calmElapsed)")

        print("WorldModel visibility-first 3-state freshness, Space/covered/minimized diff, partly-covered recording, minimized hints, AX calm-settle, displays, retained tabs, fresh OCR and VoiceControl Hop-3 passed")
    }
}
