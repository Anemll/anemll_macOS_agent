import AppKit
import Carbon.HIToolbox
import Vision

/// The local panel owns its observations. Clients cannot confirm a tab switch
/// or supply a model-generated AX identifier. Only immutable identity handles
/// and fingerprints survive the short-lived cache.
@MainActor
final class PanelTabController {
    struct Runtime {
        var foreground: @MainActor () -> NSRunningApplication? = VoiceActions.foregroundApplication
        var active: @MainActor () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        var applications: @MainActor () -> [NSRunningApplication] = {
            NSWorkspace.shared.runningApplications.filter {
                !$0.isTerminated && $0.processIdentifier != getpid() && $0.activationPolicy == .regular
            }
        }
        var now: @MainActor () -> ContinuousClock.Instant = { .now }
        #if COMMAND_PANEL_TESTS
        // Only a test child can substitute an inert document snapshot.
        var replayClose: (@MainActor (DesktopDirectory.MenuEntry) throws -> String)?
        var replayPage: (@MainActor () throws -> AgentPointer.Document?)?
        #endif
        var browserName: @MainActor (NSRunningApplication) -> String = { $0.localizedName ?? "" }
        var searchTarget: @Sendable (pid_t,Bool) throws -> AgentPointer.SearchTarget = {
            try AgentPointer.searchTarget(pid:$0,address:$1)
        }
        var fillSearch: @Sendable (AgentPointer.SearchTarget,String,Bool) throws -> Bool = {
            try AgentPointer.fillSearch($0,text:$1,submit:$2)
        }
        var select: @Sendable (pid_t, AgentPointer.TabObservation, Int) throws -> AgentPointer.TabObservation = {
            pid, observation, index in
            try AgentPointer.selectNativeTab(pid: pid, expected: observation, index: index, isCurrent: { !Task.isCancelled })
        }
    }

    private let runtime: Runtime
    private let voice: VoiceControl
    private let model: GemmaClassifier
    private let pages: PanelPageController
    weak var cursorOverlay: CursorOverlay?
    private var selecting: Task<AgentPointer.TabObservation, Error>?
    private struct SelectionGoal {
        let revision: UUID
        let target: AgentPointer.NativeTabReference
        let undo: Bool
    }
    private typealias Pair = TabPair<AgentPointer.AXIdentity>
    // Counts and names can refer to the previous read, even with more than
    // two tabs. Never reuse titles, a selected index or a background action.
    private struct Scope {
        let app: NSRunningApplication
        let focused: AgentPointer.AXIdentity
        let window: AgentPointer.AXIdentity
        let inventory: [Pair.Item]
        let expiry: ContinuousClock.Instant
        // Conversational state only. No actionable reference or consent.
        var unresolvedSwitch: TabIntent.Goal?
        var alternatives = [Int]()

        init(_ app: NSRunningApplication, _ tabs: AgentPointer.TabObservation, now: ContinuousClock.Instant) {
            self.app = app
            focused = tabs.focusedIdentity
            window = tabs.identity
            inventory = tabs.tabs.map { Pair.Item(id:$0.identity,title:$0.title,selected:$0.selected) }
            expiry = now + .seconds(120)
        }
    }
    private var lastScope: Scope?
    private let tabCache: WindowObservationCache
    /// Persistent per-window structural control IDs so controls keep the same
    /// `c1..cN` identity across steps even when sibling elements appear or reorder.
    private var stableControlIDs = [CGWindowID: [String: String]]()
    private var nextControlIndex = [CGWindowID: Int]()
    private var stableControlSurface = [CGWindowID: String]()
    private struct FrontWindowScan: @unchecked Sendable {
        let local: (focus: AgentPointer.AXIdentity, controls: [AgentPointer.StructuredControl], window: String, bounds: CGRect, reasons: [AgentPointer.ScanReason])?
        let tabs: AgentPointer.TabObservation?
        let menus: [DesktopDirectory.MenuEntry]
        let axFS: Bool
        let sheet: Bool
        let focusC: String?
    }
    private struct PreObservedSnapshot {
        let pid: pid_t
        let windowID: CGWindowID?
        let sceneRevision: Int
        let at: ContinuousClock.Instant
        let scan: FrontWindowScan
    }
    private var preObserved: PreObservedSnapshot?

    /// Resets a window's control ID table when its document/page surface changed and
    /// fewer than 20% of prior control keys remain, keeping IDs compact (`c1..cN`) while
    /// preserving exact identity for controls that stay visible across steps.
    private func prepareStableControlScope(windowID: CGWindowID, surfaceKey: String, keys: Set<String>) {
        guard !surfaceKey.isEmpty else { return }
        if let prevSurface = stableControlSurface[windowID], prevSurface != surfaceKey,
           let existing = stableControlIDs[windowID], !existing.isEmpty {
            let surviving = existing.keys.filter { keys.contains($0) }.count
            if surviving * 5 < existing.count {
                stableControlIDs[windowID] = nil
                nextControlIndex[windowID] = nil
            }
        }
        stableControlSurface[windowID] = surfaceKey
    }

    private func stableID(for windowID: CGWindowID, container: String, role: String, normLabel: String, occurrence: Int) -> String {
        let key = "\(container)|\(role)|\(normLabel)|\(occurrence)"
        if let existing = stableControlIDs[windowID]?[key] {
            return existing
        }
        let next = (nextControlIndex[windowID] ?? 0) + 1
        nextControlIndex[windowID] = next
        var map = stableControlIDs[windowID] ?? [:]
        let assigned = "c\(next)"
        map[key] = assigned
        stableControlIDs[windowID] = map
        if stableControlIDs.count > 24 {
            let keep = Set(stableControlIDs.keys.sorted().suffix(16))
            stableControlIDs = stableControlIDs.filter { keep.contains($0.key) }
            nextControlIndex = nextControlIndex.filter { keep.contains($0.key) }
            stableControlSurface = stableControlSurface.filter { keep.contains($0.key) }
        }
        return assigned
    }
    var world: DesktopWorldStore { pages.scene.world }
    private var lastPair: Pair?
    private var pairRevision = UUID()
    private var qwenFocus: AgentPointer.AXIdentity?
    private var qwenRevision = UUID()
    private let applicationRevision = UUID()
    private var forgetPair: Task<Void, Never>?

    init(voice: VoiceControl, model: GemmaClassifier, runtime: Runtime = Runtime()) {
        self.voice = voice
        self.model = model
        self.runtime = runtime
        self.pages = PanelPageController(voice:voice,model:model,runtime:runtime)
        tabCache = WindowObservationCache()
        pages.scene.onReset = { [weak self] in self?.invalidate() }
        voice.clearContext = { [weak self] in self?.invalidate() }
        voice.autoScrollPrepare = { bounds in
            guard let bounds else { return }
            if let cur = ScreenAndInput.mouseLocation(), bounds.insetBy(dx: 8, dy: 8).contains(cur) {
                return
            }
            _ = ScreenAndInput.move(to: CGPoint(x: bounds.midX, y: bounds.midY))
        }
        voice.autoScrollTick = { dy in
            ScreenAndInput.scroll(dx: 0, dy: dy)
        }
        voice.desktopDirectory = { [weak self] in
            let includeMenus = self?.voice.useDesktopHints ?? true
            return await DesktopDirectory.captureLive(includeMenus: includeMenus)
        }
        voice.agentToolRuntime = { [weak self] in
            AgentToolRuntime(
                observe: { text in await self?.observeAgentSnapshot(for: text) ?? AgentWorldSnapshot(frontApp: "", frontWindow: "", tabs: [], controls: [], runningApps: [], installedApps: [], screenText: nil) },
                readScreen: { text in await self?.readAgentScreenOCR(for: text) ?? [] },
                readDesktopScreen: { text in await self?.readAgentDesktopOCR(for: text) ?? [] },
                captureScreen: { region in await self?.captureAgentWindowJPEG(region: region) },
                captureDesktopScreen: { region in await self?.captureAgentDesktopJPEG(region: region) },
                execute: { call, snapshot, confirmed in
                    guard let self else { throw CancellationError() }
                    return try await self.executeAgentTool(call, snapshot: snapshot, confirmed: confirmed)
                },
                confirm: { prompt, action in
                    self?.voice.ask([.init(name: prompt, resolve: action)], selection: true)
                },
                onProgress: { label in
                    self?.voice.setAgentProgress(label)
                },
                onQwenActivity: { kind in
                    self?.voice.setQwenActivity(kind)
                },
                onLog: { entry in
                    self?.voice.logText("agent.tool", entry)
                },
                waitForSettle: { [weak self] in
                    await self?.world.waitForAXCalm()
                },
                onWorldMismatch: { [weak self] expected, diag, rebuilt in
                    self?.world.recordMismatch(expected: expected, diagnosis: diag, rebuilt: rebuilt)
                },
                shadowSnapshotCurrent: { [weak self] snapshot in
                    guard let self else { return false }
                    return snapshot.matchesShadowScene(self.world.model, activePID: self.runtime.active(),
                                                       revision: self.pages.scene.revision)
                }
            )
        }
        voice.menuFocus = { pid in
            guard let focus = try? AgentPointer.focusedIdentity(pid:pid) else { return nil }
            return { (try? AgentPointer.focusedIdentity(pid:pid)) == focus }
        }
        voice.executeMenu = { [weak self] pid, entry, appName in
            guard let self, self.runtime.active() == pid else {
                throw VoiceFailure("The active window changed. Nothing executed.")
            }
            return try await ActionCoordinator.shared.perform {
                try Task.checkCancellation()
                _ = try DesktopDirectory.pressMenuItem(pid: pid, path: entry.path)
                if let win = self.world.model.frontWindow, win.pid == pid {
                    self.world.invalidateWindow(pid: pid, windowID: win.id)
                }
                CCTrace.event("menu.executed")
                return "Executed “\(entry.displayPath)” in \(appName)."
            }
        }
        world.ocrProvider = { wid, pid in
            guard CGPreflightScreenCaptureAccess(),
                  let info = ScreenAndInput.getWindowInfo(windowID:wid),
                  let stamp = ScreenAndInput.WindowStamp(id:wid,pid:pid,info:info), stamp.onScreen,
                  let lines = try? await DisplayReading.visibleLines(stamp) else { return [] }
            return lines.prefix(160).map { line in
                DesktopWorldModel.OCRAnchor(text:String(line.text.prefix(160)),x:line.x+line.w/2,
                                            y:line.y+line.h/2,w:line.w,confidence:line.confidence)
            }
        }
        voice.worldResolve = { [weak self] text, isQuestion in
            guard let self else { return nil }
            let hints = self.voice.useDesktopHints
            _ = await self.world.refreshLive(includeMenus: hints)
            CCTrace.event("world.search",["windows":self.world.model.visibleWindows.count,
                "off_screen":self.world.model.offSpaceWindows.count,"allow_ocr":hints && !isQuestion ? 1:0])
            guard let hit = await self.world.resolveHop3(text, allowOCR: hints && !isQuestion) else { return nil }
            return DesktopWorldStore.formatMatch(hit)
        }
        voice.qwen.snapshot = { [weak self] text in
            await self?.advisoryScene(text) ?? QwenScene()
        }
        voice.observeDesktop = { [weak self] enabled in
            self?.pages.scene.observe(enabled)
            if !enabled { self?.pages.clear() }
        }
        voice.windowHints = { [weak self] in
            guard let self, self.voice.useDesktopHints else { return [] }
            self.pages.scene.refresh()
            return self.world.model.visibleWindows.filter { $0.visibility == .fullyVisible && $0.freshness == .live }
                .map(\.title).filter { !$0.isEmpty }
        }
        voice.visibleAppNames = { [weak self] in
            guard let self, self.voice.useDesktopHints else { return [] }
            var seen = Set<String>()
            var names = [String]()
            for win in self.world.model.visibleWindows where win.visibility.isVisibleToUser && win.freshness == .live {
                if !win.appName.isEmpty, seen.insert(win.appName.lowercased()).inserted {
                    names.append(win.appName)
                }
            }
            return names
        }
        voice.screenLabels = { [weak self] in
            guard let self, let app = self.runtime.foreground(),
                  let (focus, labels, roles, title, rows, safeMenuMap) = await self.screenSnapshot(app,includeTitle:JeffShadow.enabled) else { return nil }
            var screen = ScreenLabels(labels) { [weak self] in
                guard let self, let (newFocus, current, _, _, _, _) = await self.screenSnapshot(app) else {
                    CCTrace.event("world.focus_unavailable"); return false
                }
                guard focus == newFocus else { CCTrace.event("world.focus_changed"); return false }
                let before = ScreenLabels(labels).labels, after = ScreenLabels(current).labels
                if before != after {
                    CCTrace.event("world.labels_changed",["added":Set(after).subtracting(before).count,
                        "removed":Set(before).subtracting(after).count])
                    return false
                }
                return true
            }
            let appName = app.localizedName ?? "the active app"
            screen.app = app.localizedName ?? ""
            screen.window = title
            screen.roles = roles
            let pid = app.processIdentifier
            let pressableRoles: Set<String> = [
                "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
                "AXSwitch", "AXDisclosureTriangle", "AXTab", "AXLink", "AXRow", "AXCell"
            ]
            for (name, reference) in rows where screen.labels.contains(name) {
                screen.rows[name] = { [weak self] in
                    guard let self, !app.isTerminated, self.runtime.active() == pid else {
                        throw VoiceFailure("The active window changed. Nothing selected.")
                    }
                    return try await ActionCoordinator.shared.perform {
                        try Task.checkCancellation()
                        do {
                            _ = try AgentPointer.selectNativeRow(pid:pid,expected:reference,isCurrent:{ !Task.isCancelled })
                            CCTrace.event("row.verified")
                            return "Selected “" + name + "”."
                        } catch let error as AgentPointer.Failure {
                            CCTrace.event("row.unverified")
                            throw VoiceFailure(error.response.detail)
                        }
                    }
                }
            }
            screen.indicate = { [weak self] name in
                guard let self, !app.isTerminated, self.runtime.active() == pid,
                      let role = roles[name], pressableRoles.contains(role),
                      let win = self.world.model.frontWindow, win.pid == pid,
                      let found = try? AgentPointer.pressNativeControl(pid:pid,expectedFocus:focus,label:name,
                          role:role,inspectOnly:true), let point = found.point else { return }
                self.cursorOverlay?.indicateRead(from:nil,to:.screen(point,surface:.init(id:win.id,pid:pid)))
            }
            // Attach verified native press / activation closures for visible controls.
            let rowSelections = screen.rows
            for name in screen.labels {
                // Links need the document, destination and hit checks in
                // PageContext. Generic native dispatch cannot verify them.
                guard let role = roles[name], pressableRoles.contains(role), role != "AXLink" else { continue }
                screen.actions[name] = { [weak self] activate in
                    guard let self, !app.isTerminated, self.runtime.active() == pid else {
                        throw VoiceFailure("The active window changed. Nothing clicked.")
                    }
                    if !activate, let selectRow = rowSelections[name] {
                        return try await selectRow()
                    }
                    return try await ActionCoordinator.shared.perform {
                        try Task.checkCancellation()
                        do {
                            let (verb, point) = try AgentPointer.pressNativeControl(
                                pid: pid, expectedFocus: focus, label: name, role: role,
                                activate: activate, isCurrent: { !Task.isCancelled }
                            )
                            if let win = self.world.model.frontWindow, win.pid == pid {
                                if let point {
                                    self.cursorOverlay?.indicateRead(from: nil, to: .screen(point, surface: .init(id: win.id, pid: pid)))
                                }
                                self.world.invalidateWindow(pid: pid, windowID: win.id)
                            }
                            CCTrace.event("control.pressed", ["activate": activate ? 1 : 0])
                            return "\(verb) “\(name)” in \(appName)."
                        } catch let error as AgentPointer.Failure {
                            CCTrace.event("control.unverified")
                            throw VoiceFailure(error.response.detail)
                        }
                    }
                }
            }
            // Attach verified menu bar execution closures for safe menu items.
            for (name, entry) in safeMenuMap where screen.labels.contains(name) && roles[name] == "AXMenuItem" && screen.actions[name] == nil {
                screen.actions[name] = { [weak self] _ in
                    guard let self, !app.isTerminated, self.runtime.active() == pid else {
                        throw VoiceFailure("The active window changed. Nothing executed.")
                    }
                    return try await ActionCoordinator.shared.perform {
                        try Task.checkCancellation()
                        guard (try? AgentPointer.focusedIdentity(pid:pid)) == focus else {
                            throw VoiceFailure("The focused window changed. Nothing executed.")
                        }
                        _ = try DesktopDirectory.pressMenuItem(pid: pid, path: entry.path)
                        if let win = self.world.model.frontWindow, win.pid == pid {
                            self.world.invalidateWindow(pid: pid, windowID: win.id)
                        }
                        CCTrace.event("menu.executed")
                        return "Executed “\(entry.displayPath)” in \(appName)."
                    }
                }
            }
            return screen
        }
        voice.speechContext = { [weak self] in
            guard let self, let app = self.runtime.foreground() else { return SpeechScene() }
            let pid = app.processIdentifier
            guard let snapshot = try? await self.tabCache.read(pid:pid,otherWindow:false,
                expectedFocus:nil,requireFresh:false), snapshot.stripInView, !snapshot.partial, !app.isTerminated,
                self.runtime.foreground() == app else { return SpeechScene() }
            let titles = snapshot.tabs.map(\.title)
            let focus = snapshot.focusedIdentity
            return SpeechScene(tabs:titles) { [weak self] in
                guard let self, !app.isTerminated, self.runtime.foreground() == app,
                      let current = try? await self.tabCache.read(pid:pid,otherWindow:false,
                        expectedFocus:focus,requireFresh:true) else { return false }
                return current.stripInView && !current.partial && current.tabs.map(\.title) == titles &&
                    self.runtime.foreground() == app && !app.isTerminated
            }
        }
        voice.partialPrepare = { [weak self] partial in
            await self?.speculativePreObserve(partial: partial)
        }
        #if canImport(CoreAI) && !COMMAND_PANEL_TESTS
        if #available(macOS 27, *), let labels = InProcessLabels.shared {
            Task.detached(priority: .utility) {
                let appNames = DesktopDirectory.installedApps().map(\.name)
                labels.indexInBackground(appNames)
            }
        }
        #endif
        voice.browserCorrection = { [weak self] in self?.pages.correction($0) }
        voice.textEntryTurn = { [weak self] text, direct in
            guard let self else { return nil }
            self.pages.cursorOverlay = self.cursorOverlay
            if let result = try await self.pages.closeActiveTab(text) {
                self.remember(nil)
                self.tabCache.invalidate()
                return result
            }
            return try await self.pages.textEntry(text,direct:direct)
        }
        voice.browserTurn = { [weak self] input, direct in
            guard let self else { throw CancellationError() }
            self.remember(nil)
            self.tabCache.invalidate()
            self.pages.cursorOverlay = self.cursorOverlay
            return try await self.pages.input(input,direct:direct)
        }
        voice.pageTurn = { [weak self] text, direct in
            guard let self else { return nil }
            // Route relative references to the active pair before page search
            // can reinterpret “the other one” as a literal window title.
            if self.lastPair != nil, DesktopRead.referencesPair(text),
               Set(VoiceEndpoint.words(text).split(separator:" ")).isDisjoint(with:["link","links","website","page","webpage"]) {
                return nil
            }
            self.pages.cursorOverlay = self.cursorOverlay
            let answer = try await self.pages.turn(text,direct:direct)
            if answer != nil {
                // A read retires any action, but an intervening desktop
                // inspection need not discard the unfinished tab search.
                let keep = self.lastScope.flatMap { scope in
                    scope.app == self.runtime.foreground() && scope.unresolvedSwitch != nil &&
                    scope.expiry > self.runtime.now() ? scope : nil
                }
                self.remember(nil,scope:keep)
                self.tabCache.invalidate()
            }
            return answer
        }
        voice.tabTurn = { [weak self] text in
            guard let self else { return nil }
            let result = try await self.tabTurn(text)
            if result != nil { self.pages.clear() }
            return result
        }
        voice.awaitingTabAnswer = { [weak self] in
            guard let self, let scope = self.lastScope, scope.unresolvedSwitch != nil else { return false }
            return self.runtime.now() < scope.expiry && self.runtime.active() == scope.app.processIdentifier
        }
        voice.tabLookup = { [weak self] query, text in
            guard let self, let app = self.runtime.foreground() else {
                throw VoiceFailure("Bring a window with tabs to the front.")
            }
            try DesktopRead.validateScope(request: text, appName: app.localizedName ?? "")
            return try await self.readTabs(.tabs(query, otherWindow: false), pid: app.processIdentifier)
        }
        voice.contextualRead = { [weak self] text in
            guard let self, DesktopRead.isCandidate(text, hasPair: self.lastPair != nil),
                  let app = self.runtime.foreground() else { return nil }
            try DesktopRead.validateScope(request: text, appName: app.localizedName ?? "")
            let pid = app.processIdentifier
            // Snapshot the focus before waiting for the worker. A cold load can
            // outlive the window the user meant. No labels are passed to Gemma.
            let focus = await Task.detached(priority: .userInitiated) {
                try? AgentPointer.focusedIdentity(pid: pid)
            }.value
            try Task.checkCancellation()
            let version = self.pairRevision
            let includePair = self.lastPair?.pid == pid && DesktopRead.referencesPair(text)
            let reply = try await model.desktopRead(text, folder: self.voice.folder, hasPair: includePair)
            try Task.checkCancellation()
            guard let plan = try DesktopRead.resolve(reply, request: text, appName: app.localizedName ?? "")
                else { return nil }
            guard version == self.pairRevision else {
                throw VoiceFailure("The desktop changed during the request. Ask again.")
            }
            guard let focus, !app.isTerminated else {
                throw VoiceFailure("Check Accessibility access and bring the intended window forward.")
            }
            return try await self.readTabs(plan, pid: pid, expectedFocus: focus)
        }
    }

    // An isolated AX read keeps the optional experiment from displacing a
    // pending local tab lookup, confirmation or undo. No field values,
    // screenshots, full process list or application paths go into the request.
    private func advisoryScene(_ text: String) async -> QwenScene {
        var scene = QwenScene()
        // An explicit, uniquely resolved launch is independent of any window.
        // Avoid sending unrelated titles, and avoid an AX scan while the
        // foreground app may itself be changing. Keep validation local.
        if case .open(let name) = try? VoiceCommand.resolve(text,label:"OPEN"),
           let url = try? VoiceActions.application(name) {
            scene.add(.installedApp,[url.deletingPathExtension().lastPathComponent],limit:1)
            scene.revision = applicationRevision
            scene.current = { _ in (try? VoiceActions.application(name)) == url }
            return scene
        }
        guard let app = runtime.foreground(), !app.isTerminated else { return scene }
        let pid = app.processIdentifier
        let scan = Task.detached(priority:.userInitiated) {
            let labels = try? AgentPointer.focusedLabels(pid:pid)
            let tabs = Task.isCancelled ? nil : try? AgentPointer.observeTabs(pid:pid)
            return (labels,tabs)
        }
        let (labels,tabs) = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        guard !Task.isCancelled, !app.isTerminated, runtime.foreground() == app else { return scene }
        let focus = labels?.0 ?? tabs?.focusedIdentity
        if qwenFocus != focus || focus == nil {
            qwenFocus = focus
            qwenRevision = UUID()
        }
        scene.revision = qwenRevision
        scene.add(.runningApp,[app.localizedName ?? ""],limit:1)
        if let tabs, tabs.stripInView, !tabs.partial, tabs.focusedIdentity == focus {
            let selected = tabs.tabs.indices.filter { tabs.tabs[$0].selected }
            scene.addTabs(tabs.tabs.map(\.title),selected:selected.count == 1 ? selected.first : nil,command:text)
        }
        let windows = voice.windowHints?() ?? []
        scene.add(.window,QwenScene.shortlist(windows,for:text,limit:3),limit:3)
        let tools = SpeechScene.terminalTools()
        scene.add(.terminalTool,QwenScene.shortlist(tools,for:text,limit:4),limit:4)
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != getpid() }
            .compactMap(\.localizedName).sorted()
        scene.add(.runningApp,apps.filter { text.localizedCaseInsensitiveContains($0) },limit:2)
        let count = min(6,QwenAdvisor.limit - scene.names.count)
        let controls = await voice.relevantControls(labels?.1 ?? [],for:text,limit:count)
        guard !Task.isCancelled, !app.isTerminated, runtime.foreground() == app else { return QwenScene() }
        scene.add(.control,controls,limit:count)
        let observedTabs = scene.tabSummary == nil ? nil : tabs?.tabs.map { Pair.Item(id:$0.identity,title:$0.title,selected:$0.selected) }
        scene.current = { [weak self] selected in
            guard let self, !app.isTerminated, self.runtime.foreground() == app else { return false }
            if let selected {
                switch selected.kind {
                case .window:
                    guard self.voice.windowHints?().compactMap(QwenPrivacy.name).contains(selected.name) == true
                    else { return false }
                case .terminalTool:
                    guard SpeechScene.terminalTools().contains(selected.name) else { return false }
                case .runningApp:
                    guard NSWorkspace.shared.runningApplications.contains(where:{ $0.localizedName == selected.name })
                    else { return false }
                case .installedApp:
                    guard (try? VoiceActions.application(selected.name)) != nil else { return false }
                case .control, .tab: break
                }
            }
            guard let focus else { return selected?.kind != .control && selected?.kind != .tab }
            let valid = await Task.detached(priority:.userInitiated) {
                if let selected, selected.kind == .control {
                    guard let (identity,values) = try? AgentPointer.focusedLabels(pid:pid) else { return false }
                    return identity == focus && values.compactMap(QwenPrivacy.name).contains(selected.name)
                }
                if let observedTabs, selected == nil || selected?.kind == .tab {
                    guard let now = try? AgentPointer.observeTabs(pid:pid), now.stripInView,
                          !now.partial, now.focusedIdentity == focus else { return false }
                    let current = now.tabs.map { Pair.Item(id:$0.identity,title:$0.title,selected:$0.selected) }
                    return current == observedTabs
                }
                return (try? AgentPointer.focusedIdentity(pid:pid)) == focus
            }.value
            return valid && !app.isTerminated && self.runtime.foreground() == app
        }
        return scene
    }

    private func screenSnapshot(_ app: NSRunningApplication, includeTitle: Bool = false) async ->
        (AgentPointer.AXIdentity,[String],[String:String],String,[String:AgentPointer.NativeRowReference],[String:DesktopDirectory.MenuEntry])? {
        guard !app.isTerminated, runtime.foreground() == app else { return nil }
        let pid = app.processIdentifier
        let scan = Task.detached(priority:.userInitiated) {
            let local = try? AgentPointer.focusedLocalControls(pid:pid,includeTitle:includeTitle)
            let menus = DesktopDirectory.readMenuBar(pid:pid)
            return (local,menus)
        }
        let (snapshot, menuScan) = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
        let menus = menuScan.0
        guard let (focus, controls, sourceRoles, title, rows, reasons) = snapshot, !Task.isCancelled, !app.isTerminated,
              runtime.foreground() == app else { return nil }
        var labels = Array(rows.keys.sorted().prefix(16))
        labels.append(contentsOf:controls)
        let windows = voice.windowHints?() ?? []
        labels.append(contentsOf:windows.prefix(6))
        // Include enabled non-destructive AXMenuBar items so AgentLabels can
        // rank menu commands by meaning alongside visible controls (up to 96).
        let safeEntries = menus.filter { $0.enabled && !DesktopDirectory.isDestructiveMenu($0) }
        let safeMenus = safeEntries.map(\.title)
        var safeMenuMap = [String:DesktopDirectory.MenuEntry]()
        for group in Dictionary(grouping:safeEntries,by:{VoiceEndpoint.words($0.title)}).values {
            if group.count == 1, let entry = group.first { safeMenuMap[entry.title] = entry }
        }
        labels.append(contentsOf:safeMenus)
        var roles = sourceRoles
        for name in windows where roles[name] == nil { roles[name] = "AXWindow" }
        for name in safeMenus where roles[name] == nil { roles[name] = "AXMenuItem" }
        var counts = ["controls":controls.count,"rows":rows.count,"menus":safeMenus.count,
                      "windows":windows.count,"total":ScreenLabels(labels).labels.count]
        for reason in reasons { counts[reason.rawValue] = 1 }
        CCTrace.event("ax.snapshot",counts)
        if let frontWin = world.model.frontWindow, frontWin.pid == pid {
            world.recordControls(pid:pid,windowID:frontWin.id,count:controls.count,reasons:reasons.map(\.rawValue))
        }
        if CCTrace.turn != nil {
            let model = world.model
            CCTrace.event("world.context",["revision":Int(truncatingIfNeeded:model.revision),"space_epoch":Int(model.currentSpaceEpoch),
                "displays":model.displays.count,"visible":model.visibleWindows.count,
                "off_screen":model.offSpaceWindows.count,"partial_ax":reasons.isEmpty ? 0:1,
                "front_matches":model.frontWindow?.pid == pid ? 1:0])
        }
        return (focus,labels,roles,title,rows,safeMenuMap)
    }

    func invalidate() {
        pages.clear()
        DesktopDirectory.invalidate()
        voice.forgetQuestion()
        qwenFocus = nil
        preObserved = nil
        stableControlIDs.removeAll()
        nextControlIndex.removeAll()
        stableControlSurface.removeAll()
        selecting?.cancel()
        tabCache.invalidate()
        remember(nil)
    }

    private func remember(_ pair: Pair?, scope: Scope? = nil) {
        forgetPair?.cancel()
        voice.clearTabChoice()
        pairRevision = UUID()
        lastPair = pair
        lastScope = scope
        guard pair != nil || scope != nil else { forgetPair = nil; return }
        forgetPair = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            self?.remember(nil)
        }
    }

    private func tabTurn(_ text: String) async throws -> String? {
        if let lastScope, runtime.now() >= lastScope.expiry {
            CCTrace.event("tabs.context_expired")
            remember(nil)
        }
        let words = VoiceEndpoint.words(text)
        let mentionsTabs = words.split(separator:" ").contains { $0 == "tab" || $0 == "tabs" }
        let retry = lastScope?.unresolvedSwitch != nil
        // A homophone is a retrieval hint only. Always confirm the result.
        let repaired = TabIntent.repair(text,recent:retry)
        let possibleHomophone = repaired != nil
        // In a tabbed foreground window a title can stand alone, e.g.
        // "switch to release notes". Never override an installed app launch.
        let opener = #"^(?:(?:ok|okay|please) )*(?:switch to|go to|select) "#
        let implicit = !mentionsTabs && words.range(of:opener,options:.regularExpression) != nil &&
            (try? VoiceActions.application(words.replacingOccurrences(of:opener,with:"",options:.regularExpression))) == nil
        guard mentionsTabs || lastScope != nil || implicit || possibleHomophone else { return nil }
        let apps = mentionsTabs || possibleHomophone || implicit ? runtime.applications() : []
        let request = repaired ?? text
        let parsed = TabIntent.parse(request, apps:apps.compactMap(\.localizedName), recent:lastScope != nil)
        let inferred = parsed == nil && implicit
        let clue = retry && parsed == nil && !inferred ? TabIntent.refinement(text) : nil
        let refinement = parsed == nil && !inferred ? TabIntent.Refinement.parse(text,after:lastScope?.unresolvedSwitch,
            matches:lastScope?.alternatives.count ?? 0) : nil
        let correction = (refinement?.name ?? clue).map { TabIntent(goal:.named($0),owner:nil,followUp:true,select:true) }
        var inferredIntent: TabIntent?
        if inferred {
            if let scoped = words.firstMatch(of:#/^switch to (.+?) in (.+)$/#), TabQuery.instructionWords(text) == words {
                inferredIntent = TabIntent.parse("switch to \(scoped.1) tab in \(scoped.2)",
                                                apps:apps.compactMap(\.localizedName),recent:false)
            } else {
                inferredIntent = TabIntent.parse(text+" tab",apps:[],recent:false)
            }
        }
        guard var intent = parsed ?? correction ?? inferredIntent else {
            // A parser miss is not an instruction to forget the task.
            // Retire the action independently, without extending the clock.
            if !DesktopRead.referencesPair(text) {
                pairRevision = UUID()
                lastPair = nil
                voice.clearTabChoice()
                if lastScope != nil { CCTrace.event("tabs.context_kept",["unfinished":retry ? 1:0]) }
            }
            // Reject unresolved app scopes before a more general interpreter
            // could consult the wrong foreground window.
            if mentionsTabs && !VoiceCommand.isDictation(text) {
                try DesktopRead.validateScope(request:text,appName:runtime.foreground()?.localizedName ?? "")
            }
            return nil
        }

        let previous = intent.followUp ? lastScope : nil
        pairRevision = UUID()
        lastPair = nil
        voice.clearTabChoice()
        let app: NSRunningApplication
        if let owner = intent.owner {
            let matching = apps.filter { VoiceEndpoint.words($0.localizedName ?? "") == owner }
            guard matching.count == 1, let named = matching.first else {
                throw VoiceFailure("Choose one running app by name, or bring its window forward.")
            }
            app = named
        } else if let previous {
            app = previous.app
        } else {
            guard let front = runtime.foreground() else { throw VoiceFailure("Bring a window with tabs to the front.") }
            app = front
        }
        let stale = VoiceFailure("The window changed. Ask for its tabs again.")
        guard !app.isTerminated else { throw stale }
        let pid = app.processIdentifier
        let otherWindow = previous.map { $0.window != $0.focused } ?? false
        let revision = pairRevision
        if voice.useDesktopHints { pages.scene.refresh() }
        func history() -> String? {
            guard voice.useDesktopHints, !intent.select, !inferred, !otherWindow,
                  let windows = world.model.apps[pid]?.windows, windows.count == 1, let win = windows.values.first,
                  win.tabKnowledge(in:world.model.currentSpaceEpoch,watched:false) == .remembered,
                  let last = win.tabs, let result = try? intent.resolve(last.titles,selected:last.activeIndex) else { return nil }
            let age = max(0,last.observedAt.duration(to:.now).components.seconds)
            return "Last seen \(age)s ago in \(win.appName) · \(result.0). I can’t verify the current tabs."
        }
        let observation: AgentPointer.TabObservation
        do {
            observation = try await tabCache.read(pid:pid,otherWindow:otherWindow,expectedFocus:previous?.focused,
                requireFresh:true)
        } catch let error as AgentPointer.Failure {
            if inferred { return nil }
            if let last = history() { return last }
            throw VoiceFailure(error.response.detail)
        }
        try Task.checkCancellation()
        let front = runtime.foreground() == app
        guard revision == pairRevision, !app.isTerminated, front || intent.owner != nil || previous != nil,
              previous == nil || (previous?.window == observation.identity && previous?.focused == observation.focusedIdentity)
        else { throw stale }
        guard !observation.partial, !observation.tabs.isEmpty else {
            if let last = history() { return last }
            if inferred { return nil }
            if observation.tabs.isEmpty { throw VoiceFailure("I couldn’t verify a tab strip in this window.") }
            throw VoiceFailure("Only part of the tab strip was accessible. I couldn’t confirm the inventory.")
        }
        let tabs = observation.tabs
        let selected = tabs.filter(\.selected).count == 1 ? tabs.firstIndex(where:\.selected) : nil
        if !observation.stripInView, !front || otherWindow {
            if let last = history() { return last }
            if inferred { return nil }
            return "That tab strip isn’t fully in view. Bring the window forward to check it."
        }
        if observation.stripInView, voice.useDesktopHints, let surface = observation.surface {
            pages.scene.refresh()
            world.recordTabs(pid:pid,windowID:surface.id,titles:tabs.map(\.title),activeIndex:selected,partial:false)
        }
        CCTrace.event("tabs.inventory",["count":tabs.count,"active":selected.map{$0+1} ?? 0,
                                        "foreground":front ? 1:0,"selection_request":intent.select ? 1:0])
        var scope = Scope(app,observation,now:runtime.now())
        if possibleHomophone { CCTrace.event("tabs.recognition_repair") }
        if retry, !intent.select, case .position(let n) = intent.goal,
           words.range(of:#"^(?:tab )?(?:number )?\w+(?: tab)?$"#,options:.regularExpression) != nil,
           !text.contains("?"), previous != nil {
            // A short answer to a request for a number offers a new confirmation.
            intent = TabIntent(goal:.position(n),owner:nil,followUp:true,select:true)
        }
        if intent.select, let previous, previous.inventory != scope.inventory {
            // Rebuild the search on drift. No old ordinal or approval can
            // transfer to the changed inventory.
            if case .named(let name) = previous.unresolvedSwitch,
               let (_,indices) = try? TabQuery.find(name).resolve(tabs.map(\.title),selected:selected) {
                scope.unresolvedSwitch = .named(name)
                scope.alternatives = indices
                remember(nil,scope:scope)
                CCTrace.event("tabs.rebuilt",["matches":indices.count])
                let updated = indices.prefix(4).map { "\($0+1) \(tabs[$0].title.prefix(35))" }.joined(separator:" · ")
                return "Tabs changed. I checked again. Current matches · \(updated). Which number?"
            }
            remember(nil)
            throw VoiceFailure("The tab order or selection changed. Ask for the list again.")
        }
        var literalSwitchAnswer = false
        if let refinement {
            guard let previous, runtime.now() < previous.expiry, front, runtime.active() == pid else { throw stale }
            let candidates = previous.alternatives
            guard candidates.allSatisfy(tabs.indices.contains) else { throw stale }
            let labels = refinement.choices(tabs.map(\.title),selected:selected,indices:candidates)
            let start = ContinuousClock.now
            let pick = try? await model.chooseLabel(refinement.prompt,labels:labels,folder:voice.folder,thinking:false)
            try Task.checkCancellation()
            guard revision == pairRevision, runtime.active() == pid, runtime.now() < previous.expiry else { throw stale }
            CCTrace.event("tabs.context_choice",["candidates":labels.count,"choice":pick.map{$0+1} ?? 0,
                "ms":CCTrace.milliseconds(since:start)])
            let target: Int
            switch refinement.constraint(tabs.map(\.title),selected:selected,indices:candidates) {
            case .neighbor(let index):
                target = index
                CCTrace.event("tabs.geometry",["target":target+1,"agreed":pick.map{candidates[$0] == target ? 1:0} ?? -1])
            case .ambiguous:
                return "I couldn’t place that match next to a unique tab. Which tab number?"
            case .unconstrained:
                guard let pick, candidates.indices.contains(pick) else {
                    return "I couldn’t distinguish those tabs. Say the tab number or a longer title."
                }
                target = candidates[pick]
            }
            intent = TabIntent(goal:.position(target+1),owner:nil,followUp:true,select:true)
        } else if let clue {
            guard let previous, runtime.now() < previous.expiry, front, runtime.active() == pid else { throw stale }
            let titles = tabs.map(\.title)
            let direct = TabIntent.literalAnswer(clue,titles:titles)
            literalSwitchAnswer = direct != nil && mentionsTabs && !text.contains("?")
            guard let goal = direct.map({ TabIntent.Goal.position($0+1) }) ?? TabIntent.refinedGoal(clue,titles:titles) else {
                CCTrace.event("tabs.refinement_unresolved")
                // Do not redirect a clear correction to another app or to
                // a generic screen control when no title supports it.
                if clue != words { return "Which tab? Say its number or a word from its title." }
                return nil
            }
            intent = TabIntent(goal:goal,owner:nil,followUp:true,select:true)
            CCTrace.event("tabs.refinement",["literal":literalSwitchAnswer ? 1:0])
        }
        if refinement != nil {
            scope.unresolvedSwitch = previous?.unresolvedSwitch
            scope.alternatives = previous?.alternatives ?? []
        } else if intent.select { scope.unresolvedSwitch = intent.goal }
        else if previous != nil, previous?.inventory == scope.inventory {
            scope.unresolvedSwitch = previous?.unresolvedSwitch
            scope.alternatives = previous?.alternatives ?? []
        }
        let answer: String, matches: [Int]
        do {
            (answer,matches) = try intent.resolve(tabs.map(\.title),selected:selected)
        } catch {
            if inferred && (tabs.isEmpty || !words.contains("switch to ")) { return nil }
            CCTrace.event("tabs.no_match")
            remember(nil,scope:scope)
            if intent.select, case .named = intent.goal, !tabs.isEmpty {
                if case .named(let query) = intent.goal, let hint = pages.scene.locate(query) { return hint }
                let list = try TabQuery.list.resolve(tabs.map(\.title),selected:selected).0
                return "Which tab? Say its number or a word from its title. " + list
            }
            throw error
        }
        CCTrace.event("tabs.matches",["count":matches.count,"implicit":inferred ? 1:0,
            "surface":observation.surface == nil ? 0:1,"eligible":matches.filter(observation.canSelectNativeTab).count])
        let appName = app.localizedName ?? "the app"
        let prefix = (intent.owner != nil || previous != nil ? appName + " · " : "") +
            (otherWindow ? "Other window · " : "") +
            (observation.stripInView ? "" : "Accessibility inventory · some tabs out of view · ")
        if intent.select {
            if !matches.allSatisfy(observation.inView) {
                remember(nil,scope:scope)
                return "A possible match is out of view. Reveal the tab strip so I can check it."
            }
            guard matches.count == 1, let target = matches.first else {
                scope.alternatives = matches
                remember(nil,scope:scope)
                if matches.count == 2, let selected, front, !otherWindow, runtime.active() == pid,
                   matches.allSatisfy({ $0 == selected || observation.canSelectNativeTab(at:$0) }) {
                    let revision = pairRevision
                    let options = matches.map { index in
                        let name = tabs[index].title
                        let reference = observation.reference(at:index)
                        return PendingQuestion.Option(name:name) { [weak self] in
                            guard let self, self.pairRevision == revision, self.runtime.active() == pid else { throw stale }
                            guard let reference else { return "Already selected." }
                            let pair = Pair(pid:pid,window:scope.window,focused:scope.focused,otherWindow:false,
                                items:scope.inventory,matches:[selected,index],partial:false)
                            self.remember(pair,scope:scope)
                            let goal = SelectionGoal(revision:self.pairRevision,target:reference,undo:false)
                            return try await ActionCoordinator.shared.perform { try await self.switchTab(goal) }
                        }
                    }
                    if voice.previewOnly { return voice.preview("clarify the matching tabs") }
                    voice.ask(options,selection:true)
                    return "First “\(options[0].name.prefix(44))” or second “\(options[1].name.prefix(44))”? Specify a tab number or say first or second."
                }
                let choices = matches.prefix(5).map { "\($0+1) \(tabs[$0].title.prefix(38))" }
                return prefix + "\(matches.count) matching tabs · " + choices.joined(separator:" · ") +
                    ". Specify a tab number."
            }
            guard target != selected else {
                scope.unresolvedSwitch = nil
                remember(nil,scope:scope)
                return prefix + answer + " · Already selected."
            }
            guard front, !otherWindow, runtime.active() == pid else {
                remember(nil,scope:scope)
                return prefix + answer + ". Bring the \(appName) window forward to switch."
            }
        }
        // Keep the actual selection and the requested alternate, even for
        // a single match among many. A count alone never creates a button.
        var pairIndices = matches
        if matches.count == 1, let selected, matches.first != selected { pairIndices = [selected] + matches }
        let pair = Pair(pid:pid,window:observation.identity,focused:observation.focusedIdentity,
                        otherWindow:otherWindow,items:scope.inventory,matches:pairIndices,partial:false)
        remember(pair,scope:scope)
        if front && !otherWindow {
            if let target = matches.last, let end = tabs[target].position {
                let start = matches.count > 1 ? matches.first : selected
                cursorOverlay?.indicateRead(from:start.flatMap { tabs[$0].position },to:end)
            }
            if runtime.active() == pid { offerSelection(in:observation,undo:false) }
        }
        if intent.select {
            if voice.previewOnly { return voice.preview("switch to " + String(answer.prefix(90))) }
            guard voice.tabChoice != nil else {
                CCTrace.event("tabs.no_handle")
                throw VoiceFailure("I found the tab but couldn’t verify a unique, selectable native target.")
            }
            // Only an explicit, unambiguous, high-confidence final spoken
            // request can use this shortcut. It shares the same fresh AX
            // checks and inverse as the visible Switch button.
            let ready = voice.clearSpokenTurn || (literalSwitchAnswer && voice.checkedTabAnswer)
            if ready, refinement == nil, !inferred, !possibleHomophone, clue == nil || literalSwitchAnswer, mentionsTabs {
                return try await voice.acceptSpokenTab(literalAnswer:literalSwitchAnswer)
            }
            voice.askToSwitch()
            return "Switch to tab \((matches.first ?? 0)+1)? Say yes or no. " + String(answer.prefix(64)) + " · Confirm with Switch tab."
        }
        return prefix + answer
    }

    private func readTabs(_ plan: DesktopRead, pid: pid_t,
                          expectedFocus: AgentPointer.AXIdentity? = nil) async throws -> String {
        let stale = VoiceFailure("The window or tabs changed. Ask for the tab list again.")
        let otherWindow: Bool
        switch plan {
        case .tabs(_, let other):
            remember(nil)
            otherWindow = other
        case .alternate:
            guard let pair = lastPair, pair.pid == pid else {
                throw VoiceFailure("First ask for two matching tabs, including the selected one.")
            }
            otherWindow = pair.otherWindow
        }

        guard runtime.foreground()?.processIdentifier == pid else {
            invalidate()
            throw stale
        }
        let observation: AgentPointer.TabObservation
        do {
            observation = try await tabCache.read(pid: pid, otherWindow: otherWindow,
                expectedFocus: expectedFocus, requireFresh: true)
        } catch let failure as AgentPointer.Failure {
            remember(nil)
            throw VoiceFailure(failure.response.detail)
        }
        try Task.checkCancellation()
        guard runtime.foreground()?.processIdentifier == pid,
              expectedFocus == nil || observation.focusedIdentity == expectedFocus else {
            remember(nil)
            throw stale
        }
        guard observation.stripInView || observation.tabs.isEmpty else {
            remember(nil)
            throw VoiceFailure("I can’t verify the whole tab strip. Bring it into view first.")
        }
        let tabs = observation.tabs
        let items = tabs.map { Pair.Item(id: $0.identity, title: $0.title, selected: $0.selected) }
        let selected = tabs.filter(\.selected).count == 1 ? tabs.firstIndex(where: \.selected) : nil
        let answer: String
        let matches: [Int]
        switch plan {
        case .alternate:
            guard let index = lastPair?.otherIndex(pid: pid, window: observation.identity,
                focused: observation.focusedIdentity, items: items, partial: observation.partial) else {
                remember(nil)
                throw stale
            }
            answer = "Other tab · \(String(tabs[index].title.prefix(130)))"
            matches = [index]
        case .tabs(let query, _):
            if tabs.isEmpty && !observation.partial && otherWindow {
                throw VoiceFailure("The other window has no accessible tabs.")
            }
            do {
                (answer, matches) = try query.resolve(tabs.map(\.title), selected: selected)
            } catch where observation.partial {
                throw VoiceFailure("Only part of the tab strip was accessible. I couldn’t confirm a match.")
            }
            let scope = observation.partial ? nil : runtime.foreground().map { Scope($0,observation,now:runtime.now()) }
            remember(Pair(pid: pid, window: observation.identity, focused: observation.focusedIdentity,
                          otherWindow: otherWindow, items: items, matches: matches, partial: observation.partial),
                     scope:scope)
        }
        if let last = matches.last, let end = tabs[last].position {
            let start = matches.count > 1 ? matches.first : selected
            cursorOverlay?.indicateRead(from: start.flatMap { tabs[$0].position }, to: end)
        }
        offerSelection(in: observation, undo: false)
        let prefix = (otherWindow ? "Other window · " : "") + (observation.partial ? "Partial list · " : "")
        return prefix + answer
    }

    /// Only the local panel can confirm a switch. The model supplies neither
    /// the target nor the effect. Keep the original pair across a tab reorder.
    private func offerSelection(in observation: AgentPointer.TabObservation, undo: Bool) {
        guard let pair = lastPair, !pair.otherWindow, observation.surface != nil else { return }
        let items = observation.tabs.map { Pair.Item(id: $0.identity, title: $0.title, selected: $0.selected) }
        guard let index = pair.otherIndex(pid: pair.pid, window: observation.identity,
            focused: observation.focusedIdentity, items: items, partial: observation.partial),
            let reference = observation.reference(at: index) else { return }
        let title = observation.tabs[index].title
        let goal = SelectionGoal(revision: pairRevision, target: reference, undo: undo)
        voice.offerTab(title, undo: undo) { [weak self] in
            guard let self else { throw CancellationError() }
            return try await ActionCoordinator.shared.perform {
                try await self.switchTab(goal)
            }
        }
    }

    private func switchTab(_ goal: SelectionGoal) async throws -> String {
        let stale = VoiceFailure("The tab selection changed. Ask for the tab list again.")
        guard goal.revision == pairRevision, let pair = lastPair, !pair.otherWindow,
              runtime.active() == pair.pid else { throw stale }
        // Consume the old offer even on an inconclusive reply. No retry, no global Undo.
        invalidate()
        let claim = pairRevision
        do {
            let before = try await tabCache.read(pid: pair.pid, otherWindow: false,
                                                 expectedFocus: nil, requireFresh: true)
            let items = before.tabs.map { Pair.Item(id: $0.identity, title: $0.title, selected: $0.selected) }
            guard claim == pairRevision, before.surface != nil,
                  let old = before.tabs.firstIndex(where: \.selected),
                  let next = pair.otherIndex(pid: pair.pid, window: before.identity,
                    focused: before.focusedIdentity, items: items, partial: before.partial),
                  before.reference(at: next) == goal.target
            else { throw stale }
            try Task.checkCancellation()
            let select = runtime.select
            let switchTask = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                return try select(pair.pid, before, next)
            }
            selecting = switchTask
            defer { selecting = nil }
            let after = try await withTaskCancellationHandler {
                try await switchTask.value
            } onCancel: { switchTask.cancel() }
            try Task.checkCancellation()
            guard claim == pairRevision, after.identity == before.identity, !after.partial,
                  let selected = after.tabs.firstIndex(where: { $0.identity == before.tabs[next].identity && $0.selected }),
                  after.tabs.filter(\.selected).count == 1 else {
                throw VoiceFailure("Check the window. The tab switch could not be verified.")
            }
            if let surface = after.surface, voice.useDesktopHints {
                pages.scene.refresh()
                if after.stripInView {
                    world.recordTabs(pid:pair.pid,windowID:surface.id,titles:after.tabs.map(\.title),activeIndex:selected,partial:false)
                } else {
                    world.invalidateWindow(pid:pair.pid,windowID:surface.id)
                }
            }
            if let end = after.tabs[selected].position {
                cursorOverlay?.indicateRead(from: before.tabs[old].position, to: end)
            }
            if !goal.undo, let previous = after.tabs.firstIndex(where: {
                $0.identity == before.tabs[old].identity && $0.title == before.tabs[old].title
            }) {
                let updated = after.tabs.map { Pair.Item(id: $0.identity, title: $0.title, selected: $0.selected) }
                let scope = runtime.foreground().flatMap {
                    $0.processIdentifier == pair.pid ? Scope($0,after,now:runtime.now()) : nil
                }
                remember(Pair(pid: pair.pid, window: after.identity, focused: after.focusedIdentity,
                              otherWindow: false, items: updated, matches: [previous,selected], partial: false),
                         scope:scope)
                offerSelection(in: after, undo: true)
            }
            voice.didPerformAction()
            CCTrace.event("tabs.verified",["from":old+1,"to":selected+1,"undo":goal.undo ? 1:0])
            return "Selected · " + String(after.tabs[selected].title.prefix(120))
        } catch let error as AgentPointer.Failure {
            CCTrace.event("tabs.unverified")
            throw VoiceFailure(error.response.detail)
        }
    }

    // MARK: - Agentic Tool-Calling Runtime (docs/CC-agentic-loop.md)

    /// Read-only speculative pre-observation triggered while the user is still speaking.
    /// Scans the active window's AX controls/tabs/menus once, caches the raw scan for instant
    /// reuse when speech finishes (< 2 s + unchanged window/scene), and pre-embeds labels in
    /// the background via EmbeddingGemma 2. Never mutates state or dispatches actions.
    private func speculativePreObserve(partial: String) async {
        pages.scene.refresh()
        guard let front = runtime.foreground() else { return }
        let pid = front.processIdentifier
        guard pid != getpid() else { return }
        let frontWinTitle = world.model.frontWindow?.pid == pid ? world.model.frontWindow?.title : nil
        if IsSecureEventInputEnabled() ||
            SecretRedactor.isPasswordManager(bundleID: front.bundleIdentifier, appName: front.localizedName, windowTitle: frontWinTitle) {
            return
        }
        let frontWindowID = world.model.frontWindow?.pid == pid ? world.model.frontWindow?.id : nil
        let rev = pages.scene.revision
        if let existing = preObserved, existing.pid == pid, existing.windowID == frontWindowID,
           existing.sceneRevision == rev, existing.at.duration(to: .now) < .seconds(2) {
            return
        }
        let started = ContinuousClock.now
        let scan = await Task.detached(priority: .utility) { () -> FrontWindowScan in
            let local = try? AgentPointer.focusedStructuredControls(pid: pid, includeTitle: true)
            let tabs = try? AgentPointer.observeTabs(pid: pid)
            let menus = DesktopDirectory.readMenuBar(pid: pid).0
            let axFS = AgentPointer.isFrontWindowFullScreen(pid: pid)
            let sheet = AgentPointer.hasSheetOrDialog(pid: pid)
            let focusC = AgentPointer.focusedContainer(pid: pid)
            return FrontWindowScan(local: local, tabs: tabs, menus: menus, axFS: axFS, sheet: sheet, focusC: focusC)
        }.value
        guard !Task.isCancelled else { return }
        preObserved = PreObservedSnapshot(pid: pid, windowID: frontWindowID, sceneRevision: rev, at: .now, scan: scan)
        // Feed speculative front-window observations into DesktopWorldStore immediately
        // so remembered tabs/controls/menus survive Space & app switches.
        if let frontWindowID {
            if let tabs = scan.tabs, !tabs.partial, !tabs.tabs.isEmpty {
                world.recordTabs(
                    pid: pid,
                    windowID: frontWindowID,
                    titles: tabs.tabs.map(\.title),
                    activeIndex: tabs.tabs.firstIndex(where: \.selected),
                    partial: false
                )
            }
            if let local = scan.local {
                world.recordControls(
                    pid: pid,
                    windowID: frontWindowID,
                    count: local.controls.count,
                    reasons: local.reasons.map(\.rawValue)
                )
            }
        }
        if !scan.menus.isEmpty {
            world.recordMenus(pid: pid, menus: scan.menus)
        }
        let ms = CCTrace.milliseconds(since: started)
        CCTrace.event("speculative.observe", [
            "controls": scan.local?.controls.count ?? 0,
            "tabs": scan.tabs?.tabs.count ?? 0,
            "menus": scan.menus.count,
            "ms": ms
        ])
        #if canImport(CoreAI) && !COMMAND_PANEL_TESTS
        if #available(macOS 27, *), let labels = InProcessLabels.shared {
            var toIndex = [String]()
            if let ctrls = scan.local?.controls {
                for c in ctrls.prefix(64) {
                    if let safe = QwenPrivacy.name(c.label) { toIndex.append(safe) }
                }
            }
            if let tabs = scan.tabs?.tabs {
                for t in tabs.prefix(32) {
                    if let safe = QwenPrivacy.tabTopic(t.title) ?? QwenPrivacy.name(t.title) { toIndex.append(safe) }
                }
            }
            for m in scan.menus.prefix(64) where m.enabled {
                if let safe = QwenPrivacy.name(m.displayPath) { toIndex.append(safe) }
            }
            labels.indexInBackground(toIndex)
        }
        #endif
    }

    private static func rankForUtterance(
        _ candidates: [String],
        utterance: String,
        limit: Int,
        semanticScores: [Double]? = nil
    ) -> [String] {
        guard candidates.count > limit else { return candidates }
        let words: [Substring] = VoiceEndpoint.words(utterance).split(separator: " ").filter { $0.count >= 2 }
        func score(_ idx: Int, _ text: String) -> Int {
            let terms = VoiceEndpoint.words(text).split(separator: " ")
            var best = 0
            for term in terms where term.count >= 2 {
                for word in words {
                    if word == term { best = max(best, 100); break }
                    if term.hasPrefix(word) || word.hasPrefix(term) { best = max(best, 50) }
                }
            }
            if let semanticScores, semanticScores.indices.contains(idx) {
                let sim = max(0.0, semanticScores[idx])
                if sim >= 0.42 { best += Int((sim * 120.0).rounded()) }
            }
            return best
        }
        let ranked = candidates.enumerated().map { (idx: $0.offset, score: score($0.offset, $0.element)) }
        // Keep original order for ties so KV-cache prefix stays stable.
        let picked = ranked.sorted { $0.score == $1.score ? $0.idx < $1.idx : $0.score > $1.score }
            .prefix(limit).map(\.idx).sorted()
        return picked.map { candidates[$0] }
    }

    private func observeAgentSnapshot(for text: String) async -> AgentWorldSnapshot {
        pages.scene.refresh()
        let front = runtime.foreground()
        let frontName = front?.localizedName ?? ""
        let pid = front?.processIdentifier
        let appProfile = DesktopWorldModel.AppProfile.classify(bundleID: front?.bundleIdentifier, name: frontName).rawValue
        let running = runtime.applications().compactMap(\.localizedName).sorted()
        let allApps = DesktopDirectory.installedApps()

        // Match installed apps dynamically against the utterance (lexical + EmbeddingGemma 2 semantic).
        let utteranceWords = Set(VoiceEndpoint.words(text).split(separator: " ").filter { $0.count >= 3 })
        var shortlisted = [String]()
        var seenApps = Set<String>()
        func addApp(_ name: String) {
            if seenApps.insert(name.lowercased()).inserted { shortlisted.append(name) }
        }
        for app in allApps {
            let forms = ([VoiceEndpoint.words(app.name)] + app.aliases)
            if forms.contains(where: { f in !Set(f.split(separator: " ")).isDisjoint(with: utteranceWords) }) {
                addApp(app.name)
            }
        }
        #if canImport(CoreAI) && !COMMAND_PANEL_TESTS
        if #available(macOS 27, *), let labels = InProcessLabels.shared, !allApps.isEmpty {
            let appNames = allApps.map(\.name)
            if let scores = await labels.semanticScores(query: text, candidates: appNames, maxUncached: 0) {
                let topSem = scores.enumerated()
                    .filter { $0.element >= 0.78 }
                    .sorted { $0.element > $1.element }
                    .prefix(5)
                for hit in topSem { addApp(appNames[hit.offset]) }
            }
        }
        #endif
        let installedNames = Array(shortlisted.prefix(16))

        // Enrich off-screen windows with AXMinimized (bounded <=30 ms) so minimized windows
        // are accurately reported as "minimized" instead of "another Space".
        let offScreenPIDs = Array(Set(world.model.offSpaceWindows.filter { $0.visibility != .minimized }.map(\.pid)).prefix(6))
        if !offScreenPIDs.isEmpty {
            let minMap = await Task.detached(priority: .userInitiated) { () -> [pid_t: [CGRect]] in
                let deadline = ContinuousClock.now + .milliseconds(30)
                var result = [pid_t: [CGRect]]()
                for opid in offScreenPIDs {
                    if ContinuousClock.now >= deadline { break }
                    let frames = AgentPointer.minimizedWindowFrames(pid: opid)
                    if !frames.isEmpty { result[opid] = frames }
                }
                return result
            }.value
            world.applyMinimizedHints(minMap)
        }

        // Build visibility-first world model window list (live + remembered/off-Space).
        let model = world.model
        let epoch = model.currentSpaceEpoch
        let now = ContinuousClock.now
        var worldWindows = [AgentWorldSnapshot.WindowItem]()
        func makeWindowItem(_ node: DesktopWorldModel.WindowNode) -> AgentWorldSnapshot.WindowItem? {
            guard node.pid != getpid() else { return nil }
            let cleanTitle = QwenPrivacy.name(node.title) ?? String(node.title.prefix(60))
            let ageSec = node.hasObservation ? max(0, Int(node.observedAt.duration(to: now).components.seconds)) : nil
            var remTabs: [String]? = nil
            if let t = node.tabs, !t.titles.isEmpty, node.tabKnowledge(in: epoch, watched: false, now: now) != .unknown {
                remTabs = t.titles.prefix(4).compactMap { QwenPrivacy.tabTopic($0) ?? QwenPrivacy.name($0) }
            }
            return AgentWorldSnapshot.WindowItem(
                app: node.appName,
                title: cleanTitle,
                visibility: node.visibility.rawValue,
                freshness: node.freshness.rawValue,
                ageSeconds: ageSec,
                display: model.displays.count > 1 ? node.displayPosition : nil,
                rememberedTabs: remTabs?.isEmpty == false ? remTabs : nil
            )
        }
        for node in model.visibleWindows.prefix(10) {
            if let item = makeWindowItem(node) { worldWindows.append(item) }
        }
        let hiddenNodes = (model.currentSpaceWindows.filter { !$0.visibility.isVisibleToUser } + model.offSpaceWindows)
            .filter { $0.hasObservation || $0.tabs != nil || !$0.title.isEmpty }
        for node in hiddenNodes.prefix(8) {
            if let item = makeWindowItem(node) { worldWindows.append(item) }
        }

        let frontWindowID = model.frontWindow?.pid == pid ? model.frontWindow?.id : nil
        var frontFullscreen = false
        if let fw = model.frontWindow, fw.pid == pid,
           let disp = model.displays.first(where: { $0.id == fw.displayID }) ?? model.displays.first {
            if fw.bounds.width >= disp.frame.width - 2 && fw.bounds.height >= disp.frame.height - 2 {
                frontFullscreen = true
            }
        }
        var frontWindowTitle = ""
        var tabItems = [AgentWorldSnapshot.TabItem]()
        var tabCoverage = "none"
        var axPartial = false
        var controlItems = [AgentWorldSnapshot.ControlItem]()
        var menuItems = [String]()

        var hasSheetOrDialog = false
        var hasOpenMenu = false
        var openMenuItemCount = 0
        var focusedContainer: String? = nil
        var regionCounts = [String: Int]()
        let frontIsPasswordManager = SecretRedactor.isPasswordManager(
            bundleID: front?.bundleIdentifier,
            appName: frontName,
            windowTitle: world.model.frontWindow?.title
        )
        if let pid, !frontIsPasswordManager {
            let scan: FrontWindowScan
            if let cached = preObserved,
               cached.pid == pid,
               cached.windowID == frontWindowID,
               cached.sceneRevision == pages.scene.revision,
               cached.at.duration(to: .now) < .seconds(2) {
                scan = cached.scan
                preObserved = nil
                CCTrace.event("speculative.hit", ["controls": scan.local?.controls.count ?? 0, "tabs": scan.tabs?.tabs.count ?? 0])
            } else {
                preObserved = nil
                scan = await Task.detached(priority: .userInitiated) {
                    let local = try? AgentPointer.focusedStructuredControls(pid: pid, includeTitle: true)
                    let tabs = try? AgentPointer.observeTabs(pid: pid)
                    let menus = DesktopDirectory.readMenuBar(pid: pid).0
                    let axFS = AgentPointer.isFrontWindowFullScreen(pid: pid)
                    let sheet = AgentPointer.hasSheetOrDialog(pid: pid)
                    let focusC = AgentPointer.focusedContainer(pid: pid)
                    return FrontWindowScan(local: local, tabs: tabs, menus: menus, axFS: axFS, sheet: sheet, focusC: focusC)
                }.value
            }
            if scan.axFS { frontFullscreen = true }
            hasSheetOrDialog = scan.sheet
            focusedContainer = scan.focusC
            // Feed live agentic-loop observations back into DesktopWorldStore so
            // remembered_tabs, controls, and menus persist across Space & app switches.
            if let frontWindowID {
                if let tabs = scan.tabs, !tabs.partial, !tabs.tabs.isEmpty {
                    world.recordTabs(
                        pid: pid,
                        windowID: frontWindowID,
                        titles: tabs.tabs.map(\.title),
                        activeIndex: tabs.tabs.firstIndex(where: \.selected),
                        partial: false
                    )
                }
                if let local = scan.local {
                    world.recordControls(
                        pid: pid,
                        windowID: frontWindowID,
                        count: local.controls.count,
                        reasons: local.reasons.map(\.rawValue)
                    )
                }
            }
            if !scan.menus.isEmpty {
                world.recordMenus(pid: pid, menus: scan.menus)
            }
            if let local = scan.local {
                frontWindowTitle = QwenPrivacy.name(local.window) ?? String(local.window.prefix(80))
                axPartial = !local.reasons.isEmpty
                // Visibility-first occlusion check: exclude controls whose screen center lies
                // behind an overlapping higher window (mirrors what the user actually sees).
                let frontExposure = AgentPointer.exposure(pid: pid, bounds: local.bounds, id: frontWindowID)
                var occludedCount = 0
                // Keep EVERY distinct visible exposed control (never merge duplicate labels!).
                // Filter through QwenPrivacy, compute repeat ordinals ("2 of 3"), neighbor labels
                // for list/row items, geometric positions, and unique host-owned IDs ("c1".."cN").
                let safeControls: [(raw: AgentPointer.StructuredControl, safe: String, norm: String)] = local.controls.compactMap { ctrl in
                    guard ctrl.label.count <= 80, let safe = QwenPrivacy.name(ctrl.label) else { return nil }
                    if let exp = frontExposure, !exp.regions.isEmpty, (ctrl.x != 0 || ctrl.y != 0) {
                        let ptRect = CGRect(x: CGFloat(ctrl.x - 1), y: CGFloat(ctrl.y - 1), width: 2, height: 2)
                        let visibleInParent = exp.contains(ptRect)
                        let visibleInMenu = (ctrl.container == "menu" || ctrl.role == kAXMenuItemRole)
                            && AgentPointer.isPointInOwnedTransientOverlay(pid: pid, point: CGPoint(x: ctrl.x, y: ctrl.y), parentBounds: local.bounds)
                        if !visibleInParent && !visibleInMenu {
                            occludedCount += 1
                            return nil
                        }
                    }
                    return (ctrl, safe, safe.lowercased())
                }
                if occludedCount > 0 {
                    CCTrace.event("world.occluded_controls", ["hidden": occludedCount, "kept": safeControls.count])
                }
                let stableWinKey = frontWindowID ?? CGWindowID(truncatingIfNeeded: pid)
                let surfaceKey = VoiceEndpoint.words(frontWindowTitle.isEmpty ? (scan.tabs?.tabs.first(where: \.selected)?.title ?? "") : frontWindowTitle)
                var prepSeen = [String: Int]()
                var currentKeys = Set<String>()
                for item in safeControls {
                    prepSeen[item.norm, default: 0] += 1
                    currentKeys.insert("\(item.raw.container)|\(item.raw.role)|\(item.norm)|\(prepSeen[item.norm]!)")
                }
                self.prepareStableControlScope(windowID: stableWinKey, surfaceKey: surfaceKey, keys: currentKeys)
                for item in safeControls where item.raw.container != "window" {
                    regionCounts[item.raw.container, default: 0] += 1
                }
                var totalByLabel = [String: Int]()
                for item in safeControls { totalByLabel[item.norm, default: 0] += 1 }
                var seenCount = [String: Int]()
                var enriched = [AgentWorldSnapshot.ControlItem]()
                let winOrigin = local.bounds.origin
                let winSize = local.bounds.size
                for (idx, item) in safeControls.enumerated() {
                    let count = totalByLabel[item.norm] ?? 1
                    seenCount[item.norm, default: 0] += 1
                    let ord: String? = count > 1 ? "\(seenCount[item.norm]!) of \(count)" : nil
                    let pos = Self.spatialPosition(x: item.raw.x - Int(winOrigin.x.rounded()),
                                                   y: item.raw.y - Int(winOrigin.y.rounded()), in: winSize)
                    var near: [String]? = nil
                    let isListLike = ["AXRow", "AXCell", "AXRadioButton"].contains(item.raw.role)
                        || item.raw.container == "sidebar list" || item.raw.container == "table"
                    if isListLike {
                        var neighbors = [String]()
                        if idx > 0, safeControls[idx - 1].raw.container == item.raw.container {
                            neighbors.append(safeControls[idx - 1].safe)
                        }
                        if idx + 1 < safeControls.count, safeControls[idx + 1].raw.container == item.raw.container {
                            neighbors.append(safeControls[idx + 1].safe)
                        }
                        if !neighbors.isEmpty { near = neighbors }
                    }
                    let persistentID = self.stableID(
                        for: stableWinKey,
                        container: item.raw.container,
                        role: item.raw.role,
                        normLabel: item.norm,
                        occurrence: seenCount[item.norm] ?? 1
                    )
                    enriched.append(.init(
                        id: persistentID,
                        label: item.safe,
                        role: item.raw.role,
                        container: item.raw.container,
                        owner: item.raw.owner,
                        pos: pos,
                        order: ord,
                        near: near,
                        enabled: item.raw.enabled ? nil : false,
                        actions: item.raw.actions.isEmpty ? nil : item.raw.actions,
                        selectedValue: item.raw.selectedValue.flatMap { QwenPrivacy.name($0) },
                        x: item.raw.x,
                        y: item.raw.y,
                        isDefault: item.raw.isDefault ? true : nil,
                        isCancel: item.raw.isCancel ? true : nil
                    ))
                }
                let liveMenuControls = enriched.filter { $0.owner == "menu" || $0.container == "menu" || $0.role == kAXMenuItemRole }
                let hasMenuOverlay = AgentPointer.activePopupMenuExposure(pid: pid, parentBounds: local.bounds) != nil
                if !liveMenuControls.isEmpty || hasMenuOverlay {
                    hasOpenMenu = true
                    openMenuItemCount = liveMenuControls.count
                }
                let sheetOwnedControls = enriched.filter { $0.owner == "sheet" }
                // Active Surface Scoping:
                // 1) Open popup menu owns input -> scope strictly to live menu items.
                // 2) Active modal sheet owns input -> prioritize sheet-owned controls (including its
                //    own sidebar list, Where: popup, Save/Cancel buttons) so parent-window controls
                //    behind the sheet never crowd out the Save dialog's 36-control budget!
                if !liveMenuControls.isEmpty {
                    controlItems = Array(liveMenuControls.prefix(36))
                } else if hasSheetOrDialog && !sheetOwnedControls.isEmpty {
                    controlItems = Array(sheetOwnedControls.prefix(36))
                } else if enriched.count <= 36 {
                    controlItems = enriched
                } else {
                    // Universal rank-before-cut: always preserve visible interactive input fields
                    // inside the content area plus lexical + EmbeddingGemma 2 semantic matches.
                    var semScores: [Double]? = nil
                    #if canImport(CoreAI) && !COMMAND_PANEL_TESTS
                    if #available(macOS 27, *), let labels = InProcessLabels.shared {
                        let cTexts = enriched.map(\.label)
                        semScores = await labels.semanticScores(query: text, candidates: cTexts, maxUncached: 4)
                    }
                    #endif
                    let words: [Substring] = VoiceEndpoint.words(text).split(separator: " ").filter { $0.count >= 2 }
                    let inputRoles: Set<String> = ["AXSearchField", "AXTextField", "AXTextArea", "AXComboBox"]
                    func score(_ idx: Int, _ item: AgentWorldSnapshot.ControlItem) -> Int {
                        let roleBonus = inputRoles.contains(item.role) ? (item.container == "toolbar" ? 30 : 75) : 0
                        let terms = VoiceEndpoint.words(item.label).split(separator: " ")
                        var match = 0
                        for term in terms where term.count >= 2 {
                            for word in words {
                                if word == term { match = max(match, 100); break }
                                if term.hasPrefix(word) || word.hasPrefix(term) { match = max(match, 50) }
                            }
                        }
                        if let semScores, semScores.indices.contains(idx), semScores[idx] >= 0.42 {
                            match += Int((semScores[idx] * 120.0).rounded())
                        }
                        return roleBonus + match
                    }
                    let scored = enriched.enumerated().map { (idx: $0.offset, score: score($0.offset, $0.element)) }
                    let topIndices = scored.sorted { $0.score == $1.score ? $0.idx < $1.idx : $0.score > $1.score }
                        .prefix(36).map(\.idx).sorted()
                    controlItems = topIndices.map { enriched[$0] }
                }
            }
            if let tabs = scan.tabs {
                if tabs.partial {
                    tabCoverage = "partial"
                } else if !tabs.tabs.isEmpty {
                    let totalTabs = tabs.tabs.count
                    tabCoverage = totalTabs > 12 ? "partial" : "complete"
                    // Always surface the active tab title even when >12 tabs exist.
                    if frontWindowTitle.isEmpty, let activeRaw = tabs.tabs.first(where: \.selected) {
                        frontWindowTitle = QwenPrivacy.tabTopic(activeRaw.title)
                            ?? QwenPrivacy.name(activeRaw.title)
                            ?? String(activeRaw.title.prefix(80))
                    }
                    let selectedIndices: [Int]
                    if totalTabs <= 12 {
                        selectedIndices = Array(0..<totalTabs)
                    } else {
                        // Universal >12-tab window: ALWAYS keep the active tab (true 1-based index),
                        // utterance-matching tabs, and nearest neighbors around the active tab.
                        var picked = Set<Int>()
                        let activeIdx = tabs.tabs.firstIndex(where: \.selected)
                        if let activeIdx { picked.insert(activeIdx) }
                        let queryWords: [String] = VoiceEndpoint.words(text).split(separator: " ").compactMap { w in
                            w.count >= 2 ? String(w) : nil
                        }
                        if !queryWords.isEmpty {
                            var matched = [(idx: Int, hits: Int)]()
                            for (idx, t) in tabs.tabs.enumerated() {
                                let tw = VoiceEndpoint.words(t.title)
                                var hits = 0
                                for qw in queryWords where tw.contains(qw) { hits += 1 }
                                if hits > 0 { matched.append((idx, hits)) }
                            }
                            matched.sort { a, b in a.hits == b.hits ? a.idx < b.idx : a.hits > b.hits }
                            for item in matched where picked.count < 12 { picked.insert(item.idx) }
                        }
                        if let activeIdx {
                            var delta = 1
                            while picked.count < 12 && (activeIdx - delta >= 0 || activeIdx + delta < totalTabs) {
                                if activeIdx - delta >= 0 { picked.insert(activeIdx - delta) }
                                if picked.count < 12 && activeIdx + delta < totalTabs { picked.insert(activeIdx + delta) }
                                delta += 1
                            }
                        }
                        for i in 0..<totalTabs where picked.count < 12 { picked.insert(i) }
                        selectedIndices = picked.sorted()
                    }
                    for idx in selectedIndices {
                        let tab = tabs.tabs[idx]
                        let safeTitle = QwenPrivacy.tabTopic(tab.title) ?? QwenPrivacy.name(tab.title) ?? "Tab \(idx + 1)"
                        tabItems.append(.init(index: idx + 1, title: String(safeTitle.prefix(80)), active: tab.selected))
                    }
                }
            }
            // Include up to 12 utterance-relevant enabled menu paths so the planner doesn't guess.
            // Zero hardcoded English allowlists: in native apps, retain 3rd-level menu paths (e.g.
            // File -> Open Recent -> <host>) for local lexical + EmbeddingGemma ranking; in browsers,
            // prune massive 3rd-level History/Bookmarks submenus unless a leaf/submenu overlaps the utterance.
            let normUtterance = VoiceEndpoint.words(text)
            let uttWords = Set(normUtterance.split(separator: " ").map(String.init).filter { $0.count >= 2 })
            let enabledMenus = scan.menus.filter { entry in
                guard entry.enabled else { return false }
                if appProfile == "browser", entry.path.count >= 3 {
                    let top = entry.path[0].lowercased()
                    if top == "history" || top == "bookmarks" {
                        let entryWords = Set(VoiceEndpoint.words(entry.displayPath).split(separator: " ").map(String.init).filter { $0.count >= 2 })
                        return !entryWords.isDisjoint(with: uttWords)
                    }
                }
                return true
            }.map(\.displayPath)
            if !enabledMenus.isEmpty {
                var menuSem: [Double]? = nil
                #if canImport(CoreAI) && !COMMAND_PANEL_TESTS
                if #available(macOS 27, *), enabledMenus.count > 12, let labels = InProcessLabels.shared {
                    menuSem = await labels.semanticScores(query: text, candidates: enabledMenus, maxUncached: 0)
                }
                #endif
                let matched = Self.rankForUtterance(enabledMenus, utterance: text, limit: 12, semanticScores: menuSem)
                menuItems = matched.compactMap { QwenPrivacy.name($0) }
            }
        }

        // Property-based readability + hierarchical nested environment path (zero app-name hacks).
        // When the frontmost app has NO open window on this Space (`frontWindowID == nil`),
        // report `readability: "no_window"` and `embeddedSurface: false` so a windowless app
        // (e.g. after manually closing its last window) is never mistaken for an active opaque surface.
        let hasFrontWindow = (frontWindowID != nil)
        let embeddedSurface = hasFrontWindow && (
            appProfile == "browser" || appProfile == "electron"
                || (controlItems.isEmpty && !frontName.isEmpty)
                || frontFullscreen
                || (axPartial && controlItems.count < 10)
        )
        let opaqueTerminalCanvas = hasFrontWindow && appProfile == "terminal" && controlItems.count <= 6
        let readability: String = !hasFrontWindow
            ? "no_window"
            : (controlItems.isEmpty
                ? "not_readable"
                : ((axPartial || embeddedSurface || opaqueTerminalCanvas) ? "partial" : "readable"))
        var hierarchy = ["Local Desktop"]
        if !frontName.isEmpty { hierarchy.append(frontName) }
        if !hasFrontWindow {
            hierarchy.append("(no open window)")
        } else if !frontWindowTitle.isEmpty {
            let suffix: String = readability == "not_readable"
                ? " (opaque nested surface)"
                : (opaqueTerminalCanvas
                    ? " (terminal canvas — pane text is not in AX controls, call read_screen)"
                    : (appProfile == "browser" ? " (web page)" : (embeddedSurface ? " (embedded surface)" : "")))
            hierarchy.append(frontWindowTitle + suffix)
        }
        if hasSheetOrDialog { hierarchy.append("active dialog/sheet") }
        if hasOpenMenu { hierarchy.append("active popup menu") }
        let regionSummaries: [AgentWorldSnapshot.RegionSummary]? = regionCounts.isEmpty
            ? nil
            : regionCounts.keys.sorted().map { .init(name: $0, count: regionCounts[$0]!) }
        let desktopExposureNow = AgentPointer.desktopExposure(displayBounds: CGDisplayBounds(CGMainDisplayID()))
        let desktopDisplayBounds = CGDisplayBounds(CGMainDisplayID())
        let desktopArea = max(1.0, desktopDisplayBounds.width * desktopDisplayBounds.height)
        let desktopExposedArea = desktopExposureNow.regions.reduce(0.0) { $0 + ($1.width * $1.height) }
        let desktopExposedPct = Int(((desktopExposedArea / desktopArea) * 100.0).rounded())
        let activeSurface: String? = hasOpenMenu ? "menu" : (hasSheetOrDialog ? "sheet" : nil)
        let envContext = AgentWorldSnapshot.EnvironmentContext(
            readability: readability,
            embeddedSurface: embeddedSurface,
            hasSheetOrDialog: hasSheetOrDialog,
            hierarchy: hierarchy,
            regions: regionSummaries,
            desktopExposedPct: desktopExposedPct > 0 ? desktopExposedPct : nil,
            hasOpenMenu: hasOpenMenu ? true : nil,
            activeSurface: activeSurface,
            menuItemCount: hasOpenMenu ? openMenuItemCount : nil
        )

        let effectiveWindowTitle = frontWindowTitle.isEmpty
            ? (tabItems.first(where: \.active)?.title ?? "")
            : frontWindowTitle
        return AgentWorldSnapshot(
            frontApp: frontName,
            appProfile: appProfile,
            frontWindow: effectiveWindowTitle,
            frontFullscreen: frontFullscreen,
            spaceEpoch: Int(truncatingIfNeeded: epoch),
            environment: envContext,
            tabs: tabItems,
            tabCoverage: tabCoverage,
            axPartial: axPartial,
            controls: controlItems,
            menus: menuItems,
            windows: worldWindows,
            runningApps: Array(running.prefix(24)),
            installedApps: installedNames,
            screenText: nil,
            focusedContainer: focusedContainer,
            frontPID: pid,
            frontWindowID: frontWindowID,
            sceneRevision: pages.scene.revision,
            observationRevision: world.model.frontWindow?.observationRevision
        )
    }

    private static func spatialPosition(x: Int, y: Int, in size: CGSize) -> String {
        guard size.width > 1, size.height > 1 else { return "center" }
        let fx = Double(x) / Double(size.width)
        let fy = Double(y) / Double(size.height)
        let v: String = fy < 0.25 ? "top" : (fy > 0.75 ? "bottom" : "")
        let h: String = fx < 0.25 ? "left" : (fx > 0.75 ? "right" : "")
        if v.isEmpty && h.isEmpty { return "center" }
        if v.isEmpty { return h }
        if h.isEmpty { return v }
        return "\(v) \(h)"
    }

    private func readAgentScreenOCR(for utterance: String = "") async -> [AgentWorldSnapshot.OCRItem] {
        guard CGPreflightScreenCaptureAccess() else {
            CCTrace.event("agent.ocr", ["items": 0, "raw": 0, "denied": 1])
            return []
        }
        pages.scene.refresh()
        guard let win = world.model.frontWindow else {
            // Zero standard windows on the active Space (e.g. bare Finder desktop):
            // fall back cleanly to strictly exposed desktop OCR instead of returning empty!
            return await readAgentDesktopOCR(for: utterance)
        }
        let ocrApp = runtime.applications().first(where: { $0.processIdentifier == win.pid })
        if SecretRedactor.isPasswordManager(bundleID: ocrApp?.bundleIdentifier, appName: win.appName, windowTitle: win.title) {
            CCTrace.event("agent.ocr", ["items": 0, "raw": 0, "blocked_pw_mgr": 1])
            return []
        }
        // Active Popup Menu Scope: when an owned popup menu (layer >= 25, e.g. Print sheet's
        // PDF ▾ NSMenu at layer 101) currently owns input, OCR strictly the active popup menu
        // surface (including parts extending beyond `win.bounds`) and exclude underlying sheet
        // buttons so Print/Cancel cannot leak into `screen_text`!
        if let menuRes = try? await DisplayReading.visiblePopupMenuLines(pid: win.pid, parentBounds: win.bounds, accurate: false),
           !menuRes.lines.isEmpty {
            let rawMenuItems: [AgentWorldSnapshot.OCRItem] = menuRes.lines.compactMap { line -> AgentWorldSnapshot.OCRItem? in
                guard !SecretRedactor.containsSensitiveSecret(line.text),
                      let safeText = QwenPrivacy.name(line.text) ?? (line.text.count <= 80 && !line.text.contains("@") ? line.text : nil) else {
                    return nil
                }
                let cx = line.x + line.w / 2
                let cy = line.y + line.h / 2
                return AgentWorldSnapshot.OCRItem(id: 0, text: safeText, pos: "menu", scope: "menu", x: cx, y: cy)
            }
            let menuItems: [AgentWorldSnapshot.OCRItem] = rawMenuItems.prefix(48).enumerated().map { idx, item in
                AgentWorldSnapshot.OCRItem(id: idx + 1, text: item.text, pos: item.pos, scope: "menu", x: item.x, y: item.y)
            }
            if !menuItems.isEmpty {
                CCTrace.event("agent.ocr", ["items": menuItems.count, "raw": menuRes.lines.count, "menu_scope": 1])
                return menuItems
            }
        }
        guard let anchors = await world.ocrProvider?(win.id, win.pid) else {
            CCTrace.event("agent.ocr", ["items": 0, "raw": 0])
            return []
        }
        // DisplayReading.visibleLines returns window-relative offsets; convert
        // to global Quartz screen points inside `win.bounds` for clicks & cursor.
        let originX = Int(win.bounds.minX.rounded())
        let originY = Int(win.bounds.minY.rounded())
        let size = win.bounds.size
        let allItems: [(text: String, pos: String, box: String?, x: Int, y: Int, x1: Int?, x2: Int?)] = anchors.compactMap { anchor in
            guard let safeText = AgentWorldSnapshot.OCRItem.sanitizeText(anchor.text) else {
                return nil
            }
            let pos = Self.spatialPosition(x: anchor.x, y: anchor.y, in: size)
            let box: String? = {
                guard size.width > 1, size.height > 1 else { return nil }
                let leftX = anchor.w > 0 ? max(0, anchor.x - anchor.w / 2) : anchor.x
                let rightX = anchor.w > 0 ? min(Int(size.width), anchor.x + anchor.w / 2) : anchor.x
                let x1Pct = max(0, min(100, Int((Double(leftX) / Double(size.width) * 100.0).rounded())))
                let x2Pct = max(0, min(100, Int((Double(rightX) / Double(size.width) * 100.0).rounded())))
                let yPct = max(0, min(100, Int((Double(anchor.y) / Double(size.height) * 100.0).rounded())))
                return "\(x1Pct)-\(x2Pct)%,\(yPct)%"
            }()
            let cx = originX + anchor.x
            let cy = originY + anchor.y
            let x1 = anchor.w > 0 ? (cx - anchor.w / 2) : nil
            let x2 = anchor.w > 0 ? (cx + anchor.w / 2) : nil
            return (text: safeText, pos: pos, box: box, x: cx, y: cy, x1: x1, x2: x2)
        }
        let ocrCap = 120
        let selected: [(text: String, pos: String, box: String?, x: Int, y: Int, x1: Int?, x2: Int?)]
        if allItems.count <= ocrCap {
            selected = allItems
        } else {
            // Rank against current + recent utterance while preserving short left-edge
            // UI labels (e.g. sidebar lists) so terminal prose never crowds them out.
            let words: [Substring] = VoiceEndpoint.words(utterance).split(separator: " ").filter { $0.count >= 2 }
            func score(_ item: (text: String, pos: String, box: String?, x: Int, y: Int, x1: Int?, x2: Int?)) -> Int {
                let terms = VoiceEndpoint.words(item.text).split(separator: " ")
                var best = 0
                for term in terms where term.count >= 2 {
                    for word in words {
                        if word == term { best = max(best, 100) }
                        else if term.hasPrefix(word) || word.hasPrefix(term) { best = max(best, 50) }
                    }
                }
                if item.pos.contains("left") && item.text.count <= 32 {
                    best += 30
                } else if item.text.count <= 24 {
                    best += 10
                }
                return best
            }
            let scored: [(idx: Int, score: Int)] = allItems.enumerated().map { (idx: $0.offset, score: score($0.element)) }
            let top = scored.sorted { $0.score == $1.score ? $0.idx < $1.idx : $0.score > $1.score }.prefix(ocrCap)
            let indices: [Int] = top.map(\.idx).sorted()
            selected = indices.map { allItems[$0] }
        }
        let numbered: [AgentWorldSnapshot.OCRItem] = selected.enumerated().map { idx, item in
            .init(id: idx + 1, text: item.text, pos: item.pos, box: item.box, x: item.x, y: item.y, x1: item.x1, x2: item.x2)
        }
        CCTrace.event("agent.ocr", ["items": numbered.count, "raw": allItems.count])
        return numbered
    }

    /// Privacy-safe OCR over strictly EXPOSED desktop pixels outside all visible windows,
    /// password managers, and AnemllAgentHost panels. Uses accurate Apple Vision OCR so small
    /// two-line desktop icon labels (e.g. right side of desktop) are recovered reliably.
    private func readAgentDesktopOCR(for utterance: String = "") async -> [AgentWorldSnapshot.OCRItem] {
        guard CGPreflightScreenCaptureAccess() else {
            CCTrace.event("agent.ocr_desktop", ["items": 0, "denied": 1])
            return []
        }
        guard let res = try? await DisplayReading.visibleDesktopLines(accurate: true) else {
            CCTrace.event("agent.ocr_desktop", ["items": 0, "failed": 1])
            return []
        }
        let originX = res.displayBounds.minX
        let originY = res.displayBounds.minY
        let size = res.displayBounds.size
        let allItems: [(text: String, pos: String, x: Int, y: Int)] = res.lines.compactMap { line in
            guard !SecretRedactor.containsSensitiveSecret(line.text),
                  let safeText = QwenPrivacy.name(line.text) ?? (line.text.count <= 80 && !line.text.contains("@") ? line.text : nil) else {
                return nil
            }
            let cx = line.x + line.w / 2
            let cy = line.y + line.h / 2
            let pos = "desktop " + Self.spatialPosition(x: cx - Int(originX.rounded()), y: cy - Int(originY.rounded()), in: size)
            return (text: safeText, pos: pos, x: cx, y: cy)
        }
        let selected: [(text: String, pos: String, x: Int, y: Int)]
        if allItems.count <= 48 {
            selected = allItems
        } else {
            let words: [Substring] = VoiceEndpoint.words(utterance).split(separator: " ").filter { $0.count >= 2 }
            let scored = allItems.enumerated().map { idx, item -> (idx: Int, score: Int) in
                let terms = VoiceEndpoint.words(item.text).split(separator: " ")
                var best = 0
                for t in terms where t.count >= 2 {
                    for w in words {
                        if w == t { best = max(best, 100) }
                        else if t.hasPrefix(w) || w.hasPrefix(t) { best = max(best, 50) }
                    }
                }
                return (idx, best)
            }
            let top = scored.sorted { $0.score == $1.score ? $0.idx < $1.idx : $0.score > $1.score }.prefix(48)
            selected = top.map(\.idx).sorted().map { allItems[$0] }
        }
        let numbered = selected.enumerated().map { idx, item in
            AgentWorldSnapshot.OCRItem(id: 501 + idx, text: item.text, pos: item.pos, scope: "desktop", x: item.x, y: item.y)
        }
        CCTrace.event("agent.ocr_desktop", ["items": numbered.count, "raw": allItems.count, "exposed_pct": res.exposedPct])
        return numbered
    }

    /// Captures ONLY strictly exposed desktop pixels on the active display (painting EVERY window,
    /// password manager, and AnemllAgentHost panel solid black) for explicit `scope:"desktop"` Vision.
    private func captureAgentDesktopJPEG(region: String = "full") async -> AgentVisualFrame? {
        guard CGPreflightScreenCaptureAccess() else {
            CCTrace.event("agent.vision_blocked", ["denied": 1, "desktop": 1])
            return nil
        }
        guard !IsSecureEventInputEnabled() else {
            CCTrace.event("agent.vision_blocked", ["private": 1, "desktop": 1])
            return nil
        }
        let mainID = CGMainDisplayID()
        let displayBounds = CGDisplayBounds(mainID)
        guard !displayBounds.isEmpty else { return nil }
        let view = AgentPointer.desktopExposure(displayBounds: displayBounds)
        guard !view.regions.isEmpty else {
            CCTrace.event("agent.vision_blocked", ["covered": 1, "desktop": 1])
            return nil
        }
        do {
            let capture = try await ScreenCaptureBackend.frameSource(for: .display(mainID))
            let displayImage = try await capture()
            try Task.checkCancellation()
            guard displayBounds == CGDisplayBounds(mainID) else { return nil }
            let scaleX = CGFloat(displayImage.width) / displayBounds.width
            let scaleY = CGFloat(displayImage.height) / displayBounds.height
            guard let ctx = CGContext(
                data: nil,
                width: displayImage.width,
                height: displayImage.height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: displayImage.width, height: displayImage.height))
            for r in view.regions {
                let visible = r.intersection(displayBounds)
                guard !visible.isEmpty else { continue }
                let px = (visible.minX - displayBounds.minX) * scaleX
                let pyTop = (visible.minY - displayBounds.minY) * scaleY
                let pw = visible.width * scaleX
                let ph = visible.height * scaleY
                let subRect = CGRect(x: px, y: pyTop, width: pw, height: ph).integral
                guard let sub = displayImage.cropping(to: subRect) else { continue }
                let pyBottom = CGFloat(displayImage.height) - subRect.maxY
                ctx.draw(sub, in: CGRect(x: subRect.minX, y: pyBottom, width: subRect.width, height: subRect.height))
            }
            guard let exposedImage = ctx.makeImage() else { return nil }
            let (rawRegionImage, regionBounds) = CaptureImage.cropRegion(exposedImage, bounds: displayBounds, region: region)
            let ocrSecrets = Self.findSensitiveOCRRects(in: rawRegionImage, imageBounds: regionBounds)
            guard let regionImage = SecretRedactor.maskSensitiveRects(
                in: rawRegionImage,
                imageBounds: regionBounds,
                sensitiveScreenRects: ocrSecrets
            ) else { return nil }
            let scaled = CaptureImage(regionImage, maxDimension: 896, mode: .scale)
            let cleanJPEG = try? CaptureImage.jpegData(scaled.image, quality: 0.76)
            let gridded = CaptureImage.annotatedWithGrid(scaled.image) ?? scaled.image
            let jpeg = try CaptureImage.jpegData(gridded, quality: 0.78)
            return AgentVisualFrame(
                jpegData: jpeg,
                cleanJpegData: cleanJPEG,
                width: scaled.image.width,
                height: scaled.image.height,
                bounds: regionBounds,
                windowID: 0,
                pid: 0,
                appName: "Desktop",
                redactedCount: ocrSecrets.count,
                verifyPoint: Self.makeVisualPointVerifier(cleanCrop: regionImage, regionBounds: regionBounds)
            )
        } catch {
            return nil
        }
    }

    /// Shared accurate-OCR patch refiner & hallucination guard used by BOTH window and exposed
    /// desktop Vision captures (`captureAgentWindowJPEG` & `captureAgentDesktopJPEG`).
    private static func makeVisualPointVerifier(cleanCrop: CGImage, regionBounds: CGRect) -> @Sendable (Double, Double, String) -> AgentVisualVerification {
        return { xPct, yPct, label in
            let targetNorm = VoiceEndpoint.words(label)
            guard targetNorm.count >= 2 else { return .noText }
            let cw = CGFloat(cleanCrop.width), ch = CGFloat(cleanCrop.height)
            let rx1 = max(0, (xPct / 100.0 - 0.25)) * cw
            let ry1 = max(0, (yPct / 100.0 - 0.14)) * ch
            let rx2 = min(1, (xPct / 100.0 + 0.25)) * cw
            let ry2 = min(1, (yPct / 100.0 + 0.14)) * ch
            let patchPx = CGRect(x: rx1, y: ry1, width: max(1, rx2 - rx1), height: max(1, ry2 - ry1)).integral
            guard let patch = cleanCrop.cropping(to: patchPx) else { return .noText }
            let patchBounds = CGRect(
                x: regionBounds.minX + (patchPx.minX / cw) * regionBounds.width,
                y: regionBounds.minY + (patchPx.minY / ch) * regionBounds.height,
                width: (patchPx.width / cw) * regionBounds.width,
                height: (patchPx.height / ch) * regionBounds.height
            )
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = false
            guard (try? VNImageRequestHandler(cgImage: patch, options: [:]).perform([req])) != nil else { return .noText }
            let lines: [(text: String, norm: String, pt: CGPoint)] = (req.results ?? []).compactMap { obs in
                guard let s = obs.topCandidates(1).first?.string else { return nil }
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                let bb = obs.boundingBox
                let pt = CGPoint(
                    x: patchBounds.minX + bb.midX * patchBounds.width,
                    y: patchBounds.minY + (1.0 - bb.midY) * patchBounds.height
                )
                return (trimmed, VoiceEndpoint.words(trimmed), pt)
            }
            guard !lines.isEmpty else { return .noText }

            let sortedLines = lines.sorted { $0.pt.y < $1.pt.y }
            var groupedPairs = [(text: String, norm: String, pt: CGPoint)]()
            if sortedLines.count >= 2 {
                for i in 0..<(sortedLines.count - 1) {
                    let a = sortedLines[i]
                    for j in (i + 1)..<sortedLines.count {
                        let b = sortedLines[j]
                        let dy = b.pt.y - a.pt.y
                        if dy > 44 { break }
                        guard dy >= 4, abs(b.pt.x - a.pt.x) <= 140 else { continue }
                        let combinedText = "\(a.text) \(b.text)"
                        let combinedNorm = "\(a.norm) \(b.norm)".trimmingCharacters(in: .whitespaces)
                        let mid = CGPoint(x: (a.pt.x + b.pt.x) * 0.5, y: (a.pt.y + b.pt.y) * 0.5)
                        groupedPairs.append((combinedText, combinedNorm, mid))
                    }
                }
            }
            let candidates = lines + groupedPairs
            let rawPt = CGPoint(
                x: regionBounds.minX + (xPct / 100.0) * regionBounds.width,
                y: regionBounds.minY + (yPct / 100.0) * regionBounds.height
            )
            func closest(_ hits: [(text: String, norm: String, pt: CGPoint)]) -> (text: String, norm: String, pt: CGPoint)? {
                hits.min { hypot($0.pt.x - rawPt.x, $0.pt.y - rawPt.y) < hypot($1.pt.x - rawPt.x, $1.pt.y - rawPt.y) }
            }
            if let hit = closest(candidates.filter { $0.norm == targetNorm }) {
                return .snapped(hit.pt, matchedText: hit.text)
            }
            let targetTokens = Set(targetNorm.split(separator: " "))
            if let hit = closest(candidates.filter {
                let lt = Set($0.norm.split(separator: " "))
                return !targetTokens.isEmpty && targetTokens.isSubset(of: lt)
            }) {
                return .snapped(hit.pt, matchedText: hit.text)
            }
            func bigrams(_ s: String) -> [String] {
                let chars = Array(s.filter { !$0.isWhitespace })
                guard chars.count >= 2 else { return [] }
                return (0..<(chars.count - 1)).map { String([chars[$0], chars[$0 + 1]]) }
            }
            func dice(_ a: String, _ b: String) -> Double {
                let ba = bigrams(a), bb = bigrams(b)
                guard !ba.isEmpty, !bb.isEmpty else { return 0 }
                var counts = [String: Int]()
                for g in ba { counts[g, default: 0] += 1 }
                var shared = 0
                for g in bb where (counts[g] ?? 0) > 0 { shared += 1; counts[g]! -= 1 }
                return Double(2 * shared) / Double(ba.count + bb.count)
            }
            let fuzzyHits = candidates.filter { line in
                let lineTokens = line.norm.split(separator: " ").map(String.init)
                guard !targetTokens.isEmpty, !lineTokens.isEmpty else { return false }
                return targetTokens.allSatisfy { tok in
                    let t = String(tok)
                    // Only allow fuzzy bigram snapping on 6+ char tokens (e.g. OCR typo in "Notifications"
                    // or "Downloads"); never equate distinct short words like "chart" vs "chat" or "save" vs "safe".
                    return lineTokens.contains { lt in lt == t || (t.count >= 6 && lt.count >= 6 && dice(t, lt) >= 0.66) }
                }
            }
            if let hit = closest(fuzzyHits) {
                return .snapped(hit.pt, matchedText: hit.text)
            }
            return .mismatch(observedText: lines.map(\.text))
        }
    }

    /// Captures ONLY the exposed, visible pixels of the active front window
    /// (optionally zoomed to a region of interest), overlays a subtle 10% cyan
    /// coordinate ruler grid, scales to <=1024 px JPEG for on-demand Vision
    /// (`look_at_screen`), and attaches a fast local OCR patch refiner for sub-pixel
    /// text snapping. Never reads covered pixels, refuses private windows, and
    /// never writes frames to disk.
    private func captureAgentWindowJPEG(region: String = "full") async -> AgentVisualFrame? {
        guard CGPreflightScreenCaptureAccess() else {
            CCTrace.event("agent.vision_blocked", ["denied": 1])
            return nil
        }
        pages.scene.refresh()
        guard let win = world.model.frontWindow else { return nil }
        guard QwenPrivacy.allowsVisualCapture(
            app: win.appName,
            window: win.title,
            secureInput: IsSecureEventInputEnabled()
        ) else {
            CCTrace.event("agent.vision_blocked", ["private": 1])
            return nil
        }
        guard let view = AgentPointer.exposure(pid: win.pid, bounds: win.bounds, id: win.id),
              !view.regions.isEmpty else {
            CCTrace.event("agent.vision_blocked", ["covered": 1])
            return nil
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(32, &ids, &count) == .success else { return nil }
        var bestDisplay: (id: CGDirectDisplayID, bounds: CGRect, area: CGRect)?
        for display in ids.prefix(Int(count)) {
            let db = CGDisplayBounds(display)
            let inter = db.intersection(win.bounds)
            guard !inter.isEmpty, view.regions.contains(where: { $0.intersects(inter) }) else { continue }
            if bestDisplay == nil || (inter.width * inter.height) > (bestDisplay!.area.width * bestDisplay!.area.height) {
                bestDisplay = (display, db, inter)
            }
        }
        guard let target = bestDisplay else { return nil }
        do {
            let capture = try await ScreenCaptureBackend.frameSource(for: .display(target.id))
            let displayImage = try await capture()
            try Task.checkCancellation()
            guard target.bounds == CGDisplayBounds(target.id) else { return nil }
            let scaleX = CGFloat(displayImage.width) / target.bounds.width
            let scaleY = CGFloat(displayImage.height) / target.bounds.height
            let cropRect = target.area
                .offsetBy(dx: -target.bounds.minX, dy: -target.bounds.minY)
                .applying(CGAffineTransform(scaleX: scaleX, y: scaleY))
            guard let crop = displayImage.cropping(to: cropRect) else { return nil }

            // Mask any pixels outside `view.regions` (covered by another window or floating panel).
            let fullyUncovered = view.regions.count == 1 && view.regions[0].intersection(target.area).equalTo(target.area)
            let exposedImage: CGImage
            if fullyUncovered {
                exposedImage = crop
            } else if let ctx = CGContext(
                data: nil,
                width: crop.width,
                height: crop.height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
                for r in view.regions {
                    let visible = r.intersection(target.area)
                    guard !visible.isEmpty else { continue }
                    let px = (visible.minX - target.area.minX) * scaleX
                    let pyTop = (visible.minY - target.area.minY) * scaleY
                    let pw = visible.width * scaleX
                    let ph = visible.height * scaleY
                    let subRect = CGRect(x: px, y: pyTop, width: pw, height: ph).integral
                    guard let sub = crop.cropping(to: subRect) else { continue }
                    let pyBottom = CGFloat(crop.height) - subRect.maxY
                    ctx.draw(sub, in: CGRect(x: subRect.minX, y: pyBottom, width: subRect.width, height: subRect.height))
                }
                guard let masked = ctx.makeImage() else { return nil }
                exposedImage = masked
            } else {
                return nil
            }

            // Re-validate window identity after capture so stale frames are never sent.
            pages.scene.refresh()
            guard let live = world.model.frontWindow, live.id == win.id, live.pid == win.pid else {
                return nil
            }
            let liveApp = runtime.applications().first(where: { $0.processIdentifier == win.pid })
            if Self.isSecureOrBlockedFocus(frontApp: liveApp, windowTitle: win.title, checkSecureField: false) {
                CCTrace.event("agent.vision", ["captured": 0, "blocked_pw_mgr": 1])
                return nil
            }
            let isInlinePlannerCapture = (region == "inline" || region.hasPrefix("inline:"))
            let cropSpec = region.hasPrefix("inline:")
                ? String(region.dropFirst("inline:".count))
                : (region == "inline" ? "full" : region)
            let (rawRegionImage, regionBounds) = CaptureImage.cropRegion(exposedImage, bounds: target.area, region: cropSpec)
            // Local on-device password & secret pixel redaction BEFORE scaling, gridding,
            // JPEG encoding, or sending pixels to any Vision model (local, LAN, or external API):
            // 1) Any visible password-manager / authenticator windows intersecting the crop;
            // 2) Any AXSecureTextField / password/secret AX fields inside the front window;
            // 3) Any API keys, JWTs, Luhn payment cards, SSNs, or password masks found by fast OCR.
            var sensitiveRects = Self.findSensitiveAXRects(pid: win.pid, windowBounds: regionBounds)
            let runningByPID = Dictionary(uniqueKeysWithValues: runtime.applications().map { ($0.processIdentifier, $0.bundleIdentifier) })
            for other in world.model.visibleWindows where other.bounds.intersects(regionBounds) {
                if SecretRedactor.isPasswordManager(
                    bundleID: runningByPID[other.pid] ?? nil,
                    appName: other.appName,
                    windowTitle: other.title
                ) {
                    sensitiveRects.append(other.bounds)
                }
            }
            let ocrSecrets = Self.findSensitiveOCRRects(in: rawRegionImage, imageBounds: regionBounds)
            sensitiveRects.append(contentsOf: ocrSecrets)
            guard let regionImage = SecretRedactor.maskSensitiveRects(
                in: rawRegionImage,
                imageBounds: regionBounds,
                sensitiveScreenRects: sensitiveRects
            ) else {
                CCTrace.event("agent.vision_blocked", ["mask_failed": 1])
                return nil
            }
            let redactedCount = sensitiveRects.count
            let targetMaxDim = isInlinePlannerCapture ? 640 : 896
            let targetQuality: CGFloat = isInlinePlannerCapture ? 0.72 : 0.76
            let scaled = CaptureImage(regionImage, maxDimension: targetMaxDim, mode: .scale)
            let cleanJPEG = try? CaptureImage.jpegData(scaled.image, quality: targetQuality)
            let jpeg: Data
            let outImage: CGImage
            if isInlinePlannerCapture, let cleanJPEG {
                jpeg = cleanJPEG
                outImage = scaled.image
            } else {
                let gridded = CaptureImage.annotatedWithGrid(scaled.image) ?? scaled.image
                jpeg = try CaptureImage.jpegData(gridded, quality: 0.78)
                outImage = gridded
            }

            let verifier = Self.makeVisualPointVerifier(cleanCrop: regionImage, regionBounds: regionBounds)

            return AgentVisualFrame(
                jpegData: jpeg,
                cleanJpegData: cleanJPEG,
                width: outImage.width,
                height: outImage.height,
                bounds: regionBounds,
                windowID: win.id,
                pid: win.pid,
                appName: win.appName,
                redactedCount: redactedCount,
                verifyPoint: verifier
            )
        } catch {
            return nil
        }
    }

    /// Verifies that the frontmost app (and optionally window) still matches the
    /// observation the tool call was planned from. Prevents cross-app misfires.
    private func verifyBoundForeground(snapshot: AgentWorldSnapshot) throws -> NSRunningApplication {
        guard let app = runtime.foreground() else { throw VoiceFailure("No active window.") }
        if let expectedPID = snapshot.frontPID, app.processIdentifier != expectedPID {
            throw VoiceFailure("Active app changed from \(snapshot.frontApp) to \(app.localizedName ?? "another app"). Re-observing.")
        }
        return app
    }

    private func executeAgentTool(_ call: AgentToolCall, snapshot: AgentWorldSnapshot, confirmed: Bool = false) async throws -> String {
        let ocr = snapshot.screenText ?? []
        switch call {
        case .openApp(let name):
            let resolved = DesktopDirectory.resolveApp(name)?.name ?? name
            invalidate()
            voice.releasePanelFocus?()
            do {
                return try await ActionCoordinator.shared.perform {
                    try await VoiceActions.execute(.open(resolved), atStart: nil)
                }
            } catch {
                throw VoiceFailure("\(error.localizedDescription) If “\(name)” is a website or web service rather than a local Mac app, call open_url instead.")
            }

        case .openURL(let urlString, let requestedBrowser):
            guard let url = AgentToolCall.validatedWebURL(urlString) else {
                throw VoiceFailure("Refused invalid URL.")
            }
            let prevTitle = snapshot.frontWindow
            // Browser-aware URL routing via macOS LaunchServices (zero hardcoded browser list):
            // 1) Explicit `browser` argument if supplied;
            // 2) Currently frontmost app if it is a registered https browser;
            // 3) System default browser otherwise.
            let targetBrowserURL: URL? = {
                let httpsSample = URL(string: "https://example.com")!
                let registeredBrowsers = NSWorkspace.shared.urlsForApplications(toOpen: httpsSample)
                if let requestedBrowser, !requestedBrowser.isEmpty {
                    let resolvedName = DesktopDirectory.resolveApp(requestedBrowser)?.name ?? requestedBrowser
                    let needle = VoiceEndpoint.words(resolvedName)
                    if let matched = registeredBrowsers.first(where: {
                        let base = VoiceEndpoint.words($0.deletingPathExtension().lastPathComponent)
                        return base == needle || base.contains(needle) || needle.contains(base)
                    }) {
                        return matched
                    }
                    if let appURL = DesktopDirectory.resolveApp(requestedBrowser)?.url {
                        return appURL
                    }
                }
                if let front = self.runtime.foreground(),
                   let frontURL = front.bundleURL,
                   registeredBrowsers.contains(where: { $0.standardizedFileURL == frontURL.standardizedFileURL }) {
                    return frontURL
                }
                return nil
            }()
            voice.releasePanelFocus?()
            return try await ActionCoordinator.shared.perform {
                let openedInName: String?
                if let browserURL = targetBrowserURL {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = true
                    try await NSWorkspace.shared.open([url], withApplicationAt: browserURL, configuration: config)
                    openedInName = browserURL.deletingPathExtension().lastPathComponent
                } else {
                    guard NSWorkspace.shared.open(url) else {
                        throw VoiceFailure("Couldn’t open \(url.host ?? urlString).")
                    }
                    openedInName = nil
                }
                // Wait briefly for the browser to switch/load the new URL so the next
                // world-model observation sees the newly loaded page and its real controls.
                try? await Task.sleep(for: .milliseconds(550))
                if let frontPID = self.runtime.foreground()?.processIdentifier {
                    if let win = self.world.model.frontWindow, win.pid == frontPID {
                        self.world.invalidateWindow(pid: frontPID, windowID: win.id)
                    }
                    for _ in 0..<5 {
                        if let obs = try? AgentPointer.observeTabs(pid: frontPID),
                           let activeTitle = obs.tabs.first(where: \.selected)?.title,
                           !activeTitle.isEmpty, activeTitle != prevTitle,
                           !activeTitle.lowercased().contains("untitled") {
                            break
                        }
                        try? await Task.sleep(for: .milliseconds(160))
                    }
                }
                let host = url.host ?? urlString
                return openedInName.map { "Opened \(host) in \($0)." } ?? "Opened \(host)."
            }

        case .switchTab(let index):
            let app = try verifyBoundForeground(snapshot: snapshot)
            let pid = app.processIdentifier
            let appName = app.localizedName ?? "browser"
            let expectedTitle = snapshot.tabs.first(where: { $0.index == index })?.title
            voice.releasePanelFocus?()
            return try await ActionCoordinator.shared.perform {
                let obs = try AgentPointer.observeTabs(pid: pid)
                let zero = index - 1
                guard obs.tabs.indices.contains(zero) else {
                    throw VoiceFailure("Tab \(index) does not exist.")
                }
                let liveTitle = obs.tabs[zero].title
                if let expectedTitle, !expectedTitle.isEmpty,
                   !expectedTitle.hasPrefix("Tab "),
                   !VoiceEndpoint.words(liveTitle).contains(VoiceEndpoint.words(expectedTitle).prefix(20)) &&
                   !VoiceEndpoint.words(expectedTitle).contains(VoiceEndpoint.words(liveTitle).prefix(20)) {
                    throw VoiceFailure("Tab \(index) changed since observation. Re-observing.")
                }
                if obs.tabs[zero].selected {
                    return "Already on tab \(index) · \(liveTitle.prefix(60))."
                }
                // 1. Prefer native AX tab selection (Safari).
                if (try? AgentPointer.selectNativeTab(pid: pid, expected: obs, index: zero, isCurrent: { !Task.isCancelled })) != nil {
                    if let win = self.world.model.frontWindow, win.pid == pid {
                        self.world.invalidateWindow(pid: pid, windowID: win.id)
                    }
                    return "Switched to tab \(index) · \(liveTitle.prefix(60))."
                }
                // 2. Universal browser fallback (Chrome, Brave, Arc, Edge, Firefox):
                //    click the tab's exposed AX position if visible, otherwise send Cmd+1..8.
                if !app.isActive {
                    if #available(macOS 14, *) { NSApp.yieldActivation(to: app) }
                    app.activate(options: [])
                    try? await Task.sleep(for: .milliseconds(60))
                }
                if let pos = obs.tabs[zero].position, let fb = AgentPointer.feedback(for: pos) {
                    if let win = self.world.model.frontWindow, win.pid == pid {
                        self.cursorOverlay?.indicateAction(to: .screen(fb.point, surface: .init(id: win.id, pid: pid)), activity: .press)
                        try? await Task.sleep(for: .milliseconds(120))
                    }
                    if ScreenAndInput.click(at: fb.point) {
                        try? await Task.sleep(for: .milliseconds(120))
                        if let win = self.world.model.frontWindow, win.pid == pid {
                            self.world.invalidateWindow(pid: pid, windowID: win.id)
                        }
                        return "Switched to tab \(index) · \(liveTitle.prefix(60))."
                    }
                }
                if (1...8).contains(index), Self.sendHotkey(["cmd", String(index)]) {
                    try? await Task.sleep(for: .milliseconds(120))
                    if let win = self.world.model.frontWindow, win.pid == pid {
                        self.world.invalidateWindow(pid: pid, windowID: win.id)
                    }
                    return "Switched to tab \(index) · \(liveTitle.prefix(60)) in \(appName)."
                }
                throw VoiceFailure("Couldn’t switch to tab \(index) in \(appName).")
            }

        case .closeTab:
            let app = try verifyBoundForeground(snapshot: snapshot)
            guard snapshot.appProfile == "browser" || !snapshot.tabs.isEmpty || snapshot.tabCoverage == "partial" else {
                throw VoiceFailure("\(app.localizedName ?? "This app") has no browser tab strip. Use close_window instead.")
            }
            let pid = app.processIdentifier
            voice.releasePanelFocus?()
            return try await ActionCoordinator.shared.perform {
                guard Self.sendHotkey(["cmd", "w"]) else { throw VoiceFailure("Couldn’t send Command+W.") }
                if let win = self.world.model.frontWindow, win.pid == pid {
                    self.world.invalidateWindow(pid: pid, windowID: win.id)
                }
                return "Closed current tab in \(app.localizedName ?? "app")."
            }

        case .closeWindow(let requestedApp):
            let targetApp: NSRunningApplication?
            if let requestedApp, !requestedApp.isEmpty {
                let norm = VoiceEndpoint.words(DesktopDirectory.resolveApp(requestedApp)?.name ?? requestedApp)
                targetApp = runtime.applications().first {
                    let name = VoiceEndpoint.words($0.localizedName ?? "")
                    return name == norm || name.contains(norm) || norm.contains(name)
                } ?? runtime.foreground()
            } else {
                targetApp = runtime.foreground()
            }
            guard let app = targetApp, app.processIdentifier != getpid() else {
                throw VoiceFailure("No active window to close.")
            }
            let pid = app.processIdentifier
            let appName = app.localizedName ?? "app"
            voice.releasePanelFocus?()
            if !app.isActive {
                if #available(macOS 14, *) { NSApp.yieldActivation(to: app) }
                app.activate(options: [])
                try await Task.sleep(for: .milliseconds(80))
            }
            pages.scene.refresh()
            return try await ActionCoordinator.shared.perform {
                // 1. Prefer the local macOS AXCloseButton (never swallowed by Screen Sharing / remote sessions).
                if let closePoint = try? AgentPointer.closeFocusedWindow(pid: pid) {
                    if let win = self.world.model.frontWindow, win.pid == pid {
                        self.cursorOverlay?.indicateAction(to: .screen(closePoint, surface: .init(id: win.id, pid: pid)), activity: .press)
                        self.world.invalidateWindow(pid: pid, windowID: win.id)
                    }
                    return "Closed \(appName) window."
                }
                // 2. If in full-screen or buttonless window, try standard local Close menu items.
                let closeMenus: [[String]] = [
                    ["Connection", "Close"],
                    ["File", "Close Window"],
                    ["File", "Close"],
                    ["Window", "Close"]
                ]
                for path in closeMenus {
                    if (try? DesktopDirectory.pressMenuItem(pid: pid, path: path)) != nil {
                        if let win = self.world.model.frontWindow, win.pid == pid {
                            self.world.invalidateWindow(pid: pid, windowID: win.id)
                        }
                        return "Closed \(appName) window."
                    }
                }
                // 3. Last resort: Command+W.
                guard Self.sendHotkey(["cmd", "w"]) else { throw VoiceFailure("Couldn’t close \(appName) window.") }
                if let win = self.world.model.frontWindow, win.pid == pid {
                    self.world.invalidateWindow(pid: pid, windowID: win.id)
                }
                return "Closed \(appName) window."
            }

        case .quitApp(let requestedName):
            let targetApp: NSRunningApplication?
            if let requestedName, !requestedName.isEmpty {
                let norm = VoiceEndpoint.words(DesktopDirectory.resolveApp(requestedName)?.name ?? requestedName)
                targetApp = runtime.applications().first {
                    let name = VoiceEndpoint.words($0.localizedName ?? "")
                    return name == norm || name.contains(norm) || norm.contains(name)
                }
            } else {
                targetApp = runtime.foreground()
            }
            guard let app = targetApp, app.processIdentifier != getpid() else {
                throw VoiceFailure("Couldn’t find running app “\(requestedName ?? "")”.")
            }
            let appName = app.localizedName ?? "app"
            let pid = app.processIdentifier
            voice.releasePanelFocus?()
            return try await ActionCoordinator.shared.perform {
                guard app.terminate() else {
                    throw VoiceFailure("Couldn’t quit \(appName).")
                }
                if let win = self.world.model.frontWindow, win.pid == pid {
                    self.world.invalidateWindow(pid: pid, windowID: win.id)
                }
                return "Quit \(appName)."
            }

        case .switchSpace(let direction):
            pages.scene.refresh()
            return try await ActionCoordinator.shared.perform {
                switch direction {
                case "mission_control":
                    self.voice.releasePanelFocus?()
                    let mcURL = URL(fileURLWithPath: "/System/Applications/Mission Control.app")
                    if FileManager.default.fileExists(atPath: mcURL.path), NSWorkspace.shared.open(mcURL) {
                        return "Opened Mission Control."
                    }
                    guard Self.sendHotkey(["ctrl", "up"]) else {
                        throw VoiceFailure("Couldn’t open Mission Control.")
                    }
                    return "Opened Mission Control."

                case "main":
                    self.voice.releasePanelFocus?()
                    let frontPID = self.runtime.foreground()?.processIdentifier
                    let running = self.runtime.applications().filter {
                        !$0.isTerminated && $0.processIdentifier != getpid() && $0.processIdentifier != frontPID
                    }
                    // Prefer an app that has a known window on another Space (main desktop).
                    let offSpacePIDs = self.world.model.offSpaceWindows
                        .sorted { $0.observedAt > $1.observedAt }
                        .map(\.pid)
                    let target: NSRunningApplication? =
                        offSpacePIDs.compactMap({ pid in running.first(where: { $0.processIdentifier == pid }) }).first
                        ?? running.first(where: { $0.bundleIdentifier == "com.apple.Safari" || $0.localizedName == "Rex" })
                        ?? NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
                        ?? running.first
                    guard let target else {
                        throw VoiceFailure("No desktop window found to switch to.")
                    }
                    if #available(macOS 14, *) { NSApp.yieldActivation(to: target) }
                    target.activate(options: [.activateIgnoringOtherApps])
                    self.invalidate()
                    return "Switched to main desktop (\(target.localizedName ?? "Finder"))."

                case "left", "right":
                    let frontName = (self.runtime.foreground()?.localizedName ?? "").lowercased()
                    let remoteCapture = frontName.contains("screen sharing") || frontName.contains("remote desktop")
                    if remoteCapture {
                        // Briefly pull focus away from Screen Sharing / RDP so VNC does not swallow Ctrl+Arrow.
                        NSApp.activate(ignoringOtherApps: true)
                        try? await Task.sleep(for: .milliseconds(60))
                    } else {
                        self.voice.releasePanelFocus?()
                        try? await Task.sleep(for: .milliseconds(30))
                    }
                    let key = direction == "left" ? "left" : "right"
                    let ok = Self.sendHotkey(["ctrl", key])
                    if remoteCapture {
                        try? await Task.sleep(for: .milliseconds(80))
                        self.voice.releasePanelFocus?()
                    }
                    guard ok else {
                        throw VoiceFailure("Couldn’t switch Space \(direction).")
                    }
                    self.invalidate()
                    return direction == "left" ? "Switched to left Space." : "Switched to right Space."

                default:
                    throw VoiceFailure("Unsupported Space direction: \(direction).")
                }
            }

        case .click(let target, let doubleClick, let anchorID, let controlID):
            let app = try verifyBoundForeground(snapshot: snapshot)
            let pid = app.processIdentifier
            let appName = app.localizedName ?? "app"
            voice.releasePanelFocus?()
            if !app.isActive {
                if #available(macOS 14, *) { NSApp.yieldActivation(to: app) }
                app.activate(options: [])
            }
            try await Task.sleep(for: .milliseconds(60))
            pages.scene.refresh()
            return try await ActionCoordinator.shared.perform {
                if let expectedWin = snapshot.frontWindowID,
                   let liveWin = self.world.model.frontWindow, liveWin.pid == pid, liveWin.id != expectedWin {
                    throw VoiceFailure("Active window in \(appName) changed since observation. Re-observing.")
                }
                // Serialized writer modal-scope recheck: if a modal sheet/dialog appeared after observation,
                // refuse to dispatch a click against the now-blocked parent window!
                if !snapshot.environment.hasSheetOrDialog && AgentPointer.hasSheetOrDialog(pid: pid) {
                    throw VoiceFailure("A dialog or sheet appeared in \(appName) before clicking. Re-observing.")
                }
                // If the planner tried to click a tab strip entry for the tab that is ALREADY active,
                // tell it clearly so it inspects the current page instead of looping on the tab bar.
                if let activeTab = snapshot.tabs.first(where: \.active),
                   let ctrlID = controlID,
                   let ctrl = snapshot.controls.first(where: { $0.id == ctrlID }),
                   ctrl.container == "tab group" || ctrl.role == "AXRadioButton" {
                    let activeNorm = VoiceEndpoint.words(activeTab.title)
                    let targetNorm = VoiceEndpoint.words(target)
                    if !targetNorm.isEmpty && (activeNorm == targetNorm || activeNorm.contains(targetNorm) || targetNorm.contains(activeNorm)) {
                        return "Already viewing tab “\(activeTab.title)”; inspect page controls or call read_screen to continue."
                    }
                }
                // 0a. If the model selected a unique host-owned control_id ("c4"), click its exact
                //     verified exposed AX center — ONLY if its label actually matches `target`
                //     (guards against mismatched/hallucinated control IDs like clicking "Amazon Prime"
                //     when target was "Your Orders").
                let matchedControlByID: AgentWorldSnapshot.ControlItem? = {
                    guard let controlID, let ctrl = snapshot.controls.first(where: { $0.id == controlID }),
                          ctrl.x > 0 || ctrl.y > 0 else { return nil }
                    let rawTrim = target.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Literal ID-only click (e.g. `{"tool":"click","control_id":"c6"}` where `target`
                    // was omitted or echoed as `"c6"`): accept directly by exact scoped control ID!
                    if rawTrim.isEmpty || rawTrim.caseInsensitiveCompare(controlID) == .orderedSame || rawTrim.hasPrefix("#") {
                        return ctrl
                    }
                    let targetNorm = VoiceEndpoint.words(rawTrim)
                    let labelNorm = VoiceEndpoint.words(ctrl.label)
                    guard !targetNorm.isEmpty, !labelNorm.isEmpty else { return ctrl }
                    if labelNorm == targetNorm || labelNorm.contains(targetNorm) || targetNorm.contains(labelNorm) {
                        return ctrl
                    }
                    let tWords = Set(targetNorm.split(separator: " ").filter { $0.count >= 3 })
                    let lWords = Set(labelNorm.split(separator: " ").filter { $0.count >= 3 })
                    return !tWords.isEmpty && !tWords.isDisjoint(with: lWords) ? ctrl : nil
                }()
                if let controlID {
                    guard let ctrl = matchedControlByID else {
                        let actualLabel = snapshot.controls.first(where: { $0.id == controlID })?.label ?? "unknown"
                        throw VoiceFailure("Refused click: control_id \(controlID) (“\(actualLabel)”) does not match requested target “\(target)”. Nothing clicked.")
                    }
                    guard ctrl.enabled != false else {
                        throw VoiceFailure("Refused click: control “\(ctrl.label)” (\(controlID)) is disabled.")
                    }
                    if !confirmed && VoiceControl.isSensitiveAction(ctrl.label) {
                        throw VoiceFailure("Refused unconfirmed click on sensitive control “\(ctrl.label)”.")
                    }
                    // For split buttons / AXMenuButton / AXPopUpButton offering AXShowMenu when no menu
                    // is open yet, invoke AXShowMenu directly before falling back to a screen click so
                    // the disclosure menu opens deterministically instead of firing the primary face.
                    if !doubleClick,
                       snapshot.environment.hasOpenMenu != true,
                       (ctrl.actions?.contains("show_menu") == true),
                       (ctrl.role == "AXMenuButton" || ctrl.role == "AXPopUpButton"),
                       let focus = try? AgentPointer.focusedIdentity(pid: pid),
                       let (verb, point) = try? AgentPointer.pressNativeControl(
                           pid: pid, expectedFocus: focus, label: ctrl.label, role: ctrl.role,
                           activate: true, preferShowMenu: true, isCurrent: { !Task.isCancelled }
                       ) {
                        if let win = self.world.model.frontWindow, win.pid == pid {
                            if let point {
                                self.cursorOverlay?.indicateAction(to: .screen(point, surface: .init(id: win.id, pid: pid)), activity: .press)
                            }
                            self.world.invalidateWindow(pid: pid, windowID: win.id)
                        }
                        return "\(verb) “\(ctrl.label)” in \(appName)."
                    }
                    // Pre-act fresh AX re-find (Skyfall/Freefall/DeskDive rule): never blindly click
                    // stale snapshot coordinates. Re-locate the live control in AX first; if the live
                    // AX tree shows the control disappeared or became ambiguous, abort and re-observe.
                    var pt = CGPoint(x: ctrl.x, y: ctrl.y)
                    let targetNorm = VoiceEndpoint.words(ctrl.label)
                    if let freshScan = try? AgentPointer.focusedStructuredControls(pid: pid, includeTitle: false) {
                        let matchingFresh = freshScan.controls.filter { cand in
                            VoiceEndpoint.words(cand.label) == targetNorm
                                && (cand.role == ctrl.role || ctrl.role.isEmpty)
                        }
                        if matchingFresh.count == 1 {
                            pt = CGPoint(x: matchingFresh[0].x, y: matchingFresh[0].y)
                        } else if matchingFresh.count > 1 {
                            let sameContainer = matchingFresh.filter {
                                ctrl.container == nil || $0.container == ctrl.container
                            }
                            let pool = sameContainer.isEmpty ? matchingFresh : sameContainer
                            // Prefer the nearest live match within 36 pt of the observed position;
                            // refuse if multiple controls match and none sits near the observed spot.
                            let ranked = pool.map { cand -> (AgentPointer.StructuredControl, CGFloat) in
                                let dx = CGFloat(cand.x - ctrl.x)
                                let dy = CGFloat(cand.y - ctrl.y)
                                return (cand, hypot(dx, dy))
                            }.sorted { $0.1 < $1.1 }
                            if let nearest = ranked.first, nearest.1 <= 36 {
                                pt = CGPoint(x: nearest.0.x, y: nearest.0.y)
                            } else {
                                throw VoiceFailure("Control “\(ctrl.label)” (\(controlID)) shifted ambiguously in \(appName). Re-observing.")
                            }
                        } else {
                            throw VoiceFailure("Control “\(ctrl.label)” (\(controlID)) is no longer visible in \(appName). Re-observing.")
                        }
                    } else if snapshot.sceneRevision > 0 && self.pages.scene.revision != snapshot.sceneRevision {
                        throw VoiceFailure("Window layout changed before clicking “\(ctrl.label)” (\(controlID)). Re-observing.")
                    }
                    let preClickWin = self.world.model.frontWindow?.pid == pid ? self.world.model.frontWindow : nil
                    let preClickWinID = preClickWin?.id ?? snapshot.frontWindowID
                    let preClickBounds = preClickWin?.bounds
                    let isMenuControl = (ctrl.container == "menu" || ctrl.role == kAXMenuItemRole)
                    func isControlPointExposed(winID: CGWindowID, winBounds: CGRect) -> Bool {
                        if winBounds.contains(pt),
                           AgentPointer.exposure(pid: pid, bounds: winBounds, id: winID)?.contains(CGRect(x: pt.x - 1, y: pt.y - 1, width: 2, height: 2)) == true {
                            return true
                        }
                        if isMenuControl {
                            return AgentPointer.isPointInOwnedTransientOverlay(pid: pid, point: pt, parentBounds: winBounds)
                        }
                        return false
                    }
                    if let win = preClickWin {
                        guard isControlPointExposed(winID: win.id, winBounds: win.bounds) else {
                            throw VoiceFailure("Control “\(ctrl.label)” (\(controlID)) is covered or outside \(appName).")
                        }
                        self.cursorOverlay?.indicateAction(to: .screen(pt, surface: .init(id: win.id, pid: pid)), activity: .press)
                        try? await Task.sleep(for: .milliseconds(160))
                    }
                    // Final pre-dispatch validation after pointer animation: refuse if focus,
                    // target window identity/bounds, or point exposure changed during the 160 ms glide
                    // (scoped to the target window so unrelated background window updates never abort clicks).
                    guard self.runtime.foreground()?.processIdentifier == pid else {
                        throw VoiceFailure("Active app changed before clicking “\(ctrl.label)”. Re-observing.")
                    }
                    self.pages.scene.refresh()
                    if let liveWin = self.world.model.frontWindow, liveWin.pid == pid {
                        if let preClickWinID, liveWin.id != preClickWinID {
                            throw VoiceFailure("Active window changed before clicking “\(ctrl.label)”. Re-observing.")
                        }
                        if let preClickBounds, liveWin.bounds != preClickBounds {
                            throw VoiceFailure("Target window moved or resized during pointer motion before clicking “\(ctrl.label)”. Re-observing.")
                        }
                        guard isControlPointExposed(winID: liveWin.id, winBounds: liveWin.bounds) else {
                            throw VoiceFailure("Control “\(ctrl.label)” (\(controlID)) became covered before click. Re-observing.")
                        }
                    }
                    let ok = doubleClick ? ScreenAndInput.doubleClick(at: pt) : ScreenAndInput.click(at: pt)
                    guard ok else {
                        throw VoiceFailure("Couldn’t \(doubleClick ? "double-click" : "click") “\(ctrl.label)” in \(appName).")
                    }
                    if let win = self.world.model.frontWindow, win.pid == pid {
                        self.world.invalidateWindow(pid: pid, windowID: win.id)
                        self.world.recordMention(kind: "control", name: ctrl.label, appName: appName, windowID: win.id)
                    }
                    return "\(doubleClick ? "Double-clicked" : "Clicked") “\(ctrl.label)” in \(appName)."
                }
                // 0b. If the model selected a specific numbered OCR/visual anchor (`anchor_id`), click it directly
                //     after verifying target-identity agreement, exposure, and sensitivity (never fall through!).
                if let anchorID {
                    guard let hit = ocr.first(where: { $0.id == anchorID }) else {
                        throw VoiceFailure("Anchor #\(anchorID) is no longer visible. Re-observing.")
                    }
                    let tTrim = target.trimmingCharacters(in: .whitespacesAndNewlines)
                    let isLiteralAnchorTarget = tTrim == "#\(anchorID)" || tTrim == "\(anchorID)"
                    if !isLiteralAnchorTarget, !tTrim.isEmpty, !hit.text.isEmpty,
                       tTrim.caseInsensitiveCompare(hit.text) != .orderedSame,
                       !VoiceAgentLoop.hasLexicalOverlap(query: tTrim, label: hit.text) {
                        throw VoiceFailure("Refused click: anchor #\(anchorID) (“\(hit.text)”) does not match requested target “\(tTrim)”. Nothing clicked.")
                    }
                    if !confirmed && VoiceControl.isSensitiveAction(hit.text) {
                        throw VoiceFailure("Refused unconfirmed click on sensitive control “\(hit.text)”.")
                    }
                    let pt = CGPoint(x: hit.x, y: hit.y)
                    let isDesktopAnchor = (hit.scope == "desktop") || (hit.pos?.hasPrefix("desktop") == true)
                    let preClickWin = isDesktopAnchor ? nil : (self.world.model.frontWindow?.pid == pid ? self.world.model.frontWindow : nil)
                    let preClickWinID = preClickWin?.id ?? snapshot.frontWindowID
                    let preClickBounds = preClickWin?.bounds
                    func isAnchorPointExposed(winID: CGWindowID, winBounds: CGRect) -> Bool {
                        if winBounds.contains(pt),
                           AgentPointer.exposure(pid: pid, bounds: winBounds, id: winID)?.contains(CGRect(x: pt.x - 1, y: pt.y - 1, width: 2, height: 2)) == true {
                            return true
                        }
                        return AgentPointer.isPointInOwnedTransientOverlay(pid: pid, point: pt, parentBounds: winBounds)
                    }
                    if isDesktopAnchor {
                        let deskBounds = CGDisplayBounds(CGMainDisplayID())
                        guard AgentPointer.desktopExposure(displayBounds: deskBounds).contains(CGRect(x: pt.x - 1, y: pt.y - 1, width: 2, height: 2)) else {
                            throw VoiceFailure("Desktop target “\(hit.text)” is covered. Re-observing.")
                        }
                    } else if let win = preClickWin {
                        guard isAnchorPointExposed(winID: win.id, winBounds: win.bounds) else {
                            throw VoiceFailure("Target “\(hit.text)” is covered or outside the active \(appName) window.")
                        }
                        self.cursorOverlay?.indicateAction(to: .screen(pt, surface: .init(id: win.id, pid: pid)), activity: .press)
                        try? await Task.sleep(for: .milliseconds(160))
                    }
                    if !isDesktopAnchor {
                        guard self.runtime.foreground()?.processIdentifier == pid else {
                            throw VoiceFailure("Active app changed before clicking “\(hit.text)”. Re-observing.")
                        }
                    }
                    self.pages.scene.refresh()
                    if isDesktopAnchor {
                        let deskBounds = CGDisplayBounds(CGMainDisplayID())
                        guard AgentPointer.desktopExposure(displayBounds: deskBounds).contains(CGRect(x: pt.x - 1, y: pt.y - 1, width: 2, height: 2)) else {
                            throw VoiceFailure("Desktop target “\(hit.text)” became covered before click. Re-observing.")
                        }
                    } else if let liveWin = self.world.model.frontWindow, liveWin.pid == pid {
                        if let preClickWinID, liveWin.id != preClickWinID {
                            throw VoiceFailure("Active window changed before clicking “\(hit.text)”. Re-observing.")
                        }
                        if let preClickBounds, liveWin.bounds != preClickBounds {
                            throw VoiceFailure("Target window moved or resized during pointer motion before clicking “\(hit.text)”. Re-observing.")
                        }
                        guard isAnchorPointExposed(winID: liveWin.id, winBounds: liveWin.bounds) else {
                            throw VoiceFailure("Target “\(hit.text)” became covered before click. Re-observing.")
                        }
                    }
                    let ok = doubleClick ? ScreenAndInput.doubleClick(at: pt) : ScreenAndInput.click(at: pt)
                    guard ok else {
                        throw VoiceFailure("Couldn’t \(doubleClick ? "double-click" : "click") “\(hit.text)” in \(appName).")
                    }
                    if let win = self.world.model.frontWindow, win.pid == pid {
                        self.world.invalidateWindow(pid: pid, windowID: win.id)
                    }
                    let clickLabel = (hit.text.count <= 24 && hit.text.split(separator: " ").count <= 3) ? "“\(hit.text)”" : "#\(anchorID)"
                    return "\(doubleClick ? "Double-clicked" : "Clicked") \(clickLabel) in \(appName)."
                }
                // 1. Try fresh visible AX control press/locate first.
                if let focus = try? AgentPointer.focusedIdentity(pid: pid) {
                    // For single-click, try native AXPress / AXFocused directly first.
                    if !doubleClick,
                       let (verb, point) = try? AgentPointer.pressNativeControl(
                        pid: pid, expectedFocus: focus, label: target, role: nil, activate: true, isCurrent: { !Task.isCancelled }
                       ) {
                        if let win = self.world.model.frontWindow, win.pid == pid {
                            if let point {
                                self.cursorOverlay?.indicateAction(to: .screen(point, surface: .init(id: win.id, pid: pid)), activity: .press)
                            }
                            self.world.invalidateWindow(pid: pid, windowID: win.id)
                        }
                        return "\(verb) “\(target)” in \(appName)."
                    }
                    // If doubleClick was requested OR the exposed AX control lacks AXPress/AXConfirm
                    // (e.g. Screen Sharing AXRow "m6" or custom web inputs), click/double-click its
                    // verified exposed AX center point directly with the blue Agent cursor!
                    if let (_, point) = try? AgentPointer.pressNativeControl(
                        pid: pid, expectedFocus: focus, label: target, role: nil, activate: true, inspectOnly: true, isCurrent: { !Task.isCancelled }
                    ), let pt = point {
                        if let win = self.world.model.frontWindow, win.pid == pid {
                            self.cursorOverlay?.indicateAction(to: .screen(pt, surface: .init(id: win.id, pid: pid)), activity: .press)
                            try? await Task.sleep(for: .milliseconds(160))
                        }
                        let ok = doubleClick ? ScreenAndInput.doubleClick(at: pt) : ScreenAndInput.click(at: pt)
                        if ok {
                            if let win = self.world.model.frontWindow, win.pid == pid {
                                self.world.invalidateWindow(pid: pid, windowID: win.id)
                            }
                            return "\(doubleClick ? "Double-clicked" : "Clicked") “\(target)” in \(appName)."
                        }
                    }
                }
                // 2. Fall back to fresh visible OCR global screen coordinates (unique exact/token match + exposure + risk check).
                let norm = VoiceEndpoint.words(target)
                let exact = ocr.filter { VoiceEndpoint.words($0.text) == norm }
                let hit: AgentWorldSnapshot.OCRItem? = {
                    if exact.count == 1 { return exact.first }
                    guard norm.count >= 4 else { return nil }
                    let tokenMatches = ocr.filter {
                        let ocrWords = Set(VoiceEndpoint.words($0.text).split(separator: " "))
                        let targetWords = Set(norm.split(separator: " "))
                        return !targetWords.isEmpty && targetWords.isSubset(of: ocrWords)
                    }
                    return tokenMatches.count == 1 ? tokenMatches.first : nil
                }()
                guard let hit else {
                    throw VoiceFailure("Couldn’t locate visible control “\(target)” in \(appName). Call read_screen first if needed.")
                }
                // Re-check sensitivity on the ACTUAL matched OCR label before clicking.
                if !confirmed && VoiceControl.isSensitiveAction(hit.text) {
                    throw VoiceFailure("Refused unconfirmed click on sensitive control “\(hit.text)”.")
                }
                let pt = CGPoint(x: hit.x, y: hit.y)
                if let win = self.world.model.frontWindow, win.pid == pid {
                    guard win.bounds.contains(pt),
                          AgentPointer.exposure(pid: pid, bounds: win.bounds, id: win.id)?.contains(CGRect(x: pt.x - 1, y: pt.y - 1, width: 2, height: 2)) == true else {
                        throw VoiceFailure("Target “\(target)” is covered or outside the active \(appName) window.")
                    }
                    self.cursorOverlay?.indicateAction(to: .screen(pt, surface: .init(id: win.id, pid: pid)), activity: .press)
                    try? await Task.sleep(for: .milliseconds(160))
                }
                let ok = doubleClick ? ScreenAndInput.doubleClick(at: pt) : ScreenAndInput.click(at: pt)
                guard ok else {
                    throw VoiceFailure("Couldn’t \(doubleClick ? "double-click" : "click") “\(target)” in \(appName).")
                }
                if let win = self.world.model.frontWindow, win.pid == pid {
                    self.world.invalidateWindow(pid: pid, windowID: win.id)
                }
                let clickLabel = (hit.text.count <= 24 && hit.text.split(separator: " ").count <= 3) ? "“\(hit.text)”" : "#\(hit.id)"
                return "\(doubleClick ? "Double-clicked" : "Clicked") \(clickLabel) in \(appName)."
            }

        case .clickAt(let xPct, let yPct, let doubleClick):
            let app = try verifyBoundForeground(snapshot: snapshot)
            let pid = app.processIdentifier
            let appName = app.localizedName ?? "app"
            voice.releasePanelFocus?()
            if !app.isActive {
                if #available(macOS 14, *) { NSApp.yieldActivation(to: app) }
                app.activate(options: [])
            }
            try await Task.sleep(for: .milliseconds(60))
            pages.scene.refresh()
            return try await ActionCoordinator.shared.perform {
                guard let win = self.world.model.frontWindow, win.pid == pid else {
                    throw VoiceFailure("No active \(appName) window found.")
                }
                if let expectedWin = snapshot.frontWindowID, win.id != expectedWin {
                    throw VoiceFailure("Active window in \(appName) changed since observation. Re-observing.")
                }
                let pt = CGPoint(
                    x: win.bounds.minX + (xPct / 100.0) * win.bounds.width,
                    y: win.bounds.minY + (yPct / 100.0) * win.bounds.height
                )
                guard win.bounds.contains(pt),
                      AgentPointer.exposure(pid: pid, bounds: win.bounds, id: win.id)?.contains(CGRect(x: pt.x - 1, y: pt.y - 1, width: 2, height: 2)) == true else {
                    throw VoiceFailure("Point (\(Int(xPct.rounded()))%, \(Int(yPct.rounded()))%) is covered or outside \(appName).")
                }
                self.cursorOverlay?.indicateAction(to: .screen(pt, surface: .init(id: win.id, pid: pid)), activity: .press)
                try? await Task.sleep(for: .milliseconds(150))
                let ok = doubleClick ? ScreenAndInput.doubleClick(at: pt) : ScreenAndInput.click(at: pt)
                guard ok else { throw VoiceFailure("Couldn’t click at (\(Int(xPct.rounded()))%, \(Int(yPct.rounded()))%) in \(appName).") }
                self.world.invalidateWindow(pid: pid, windowID: win.id)
                return "\(doubleClick ? "Double-clicked" : "Clicked") (\(Int(xPct.rounded()))%, \(Int(yPct.rounded()))%) in \(appName)."
            }

        case .shiftClick(let anchorID, let xPct, let yPct):
            let app = try verifyBoundForeground(snapshot: snapshot)
            let pid = app.processIdentifier
            let appName = app.localizedName ?? "app"
            voice.releasePanelFocus?()
            if !app.isActive {
                if #available(macOS 14, *) { NSApp.yieldActivation(to: app) }
                app.activate(options: [])
            }
            try await Task.sleep(for: .milliseconds(60))
            pages.scene.refresh()
            return try await ActionCoordinator.shared.perform {
                guard let win = self.world.model.frontWindow, win.pid == pid else {
                    throw VoiceFailure("No active \(appName) window found for Shift-click.")
                }
                if let expectedWin = snapshot.frontWindowID, win.id != expectedWin {
                    throw VoiceFailure("Active window in \(appName) changed since observation. Re-observing.")
                }
                let pt: CGPoint
                let label: String
                if let aid = anchorID {
                    guard let hit = ocr.first(where: { $0.id == aid }) else {
                        throw VoiceFailure("Anchor #\(aid) is not in the current screen_text — call read_screen first.")
                    }
                    let endX = hit.x2.map { min(win.bounds.maxX - 2, CGFloat($0 + 4)) } ?? CGFloat(hit.x)
                    pt = CGPoint(x: endX, y: CGFloat(hit.y))
                    label = "#\(aid)"
                } else if let xp = xPct, let yp = yPct {
                    pt = CGPoint(
                        x: win.bounds.minX + (xp / 100.0) * win.bounds.width,
                        y: win.bounds.minY + (yp / 100.0) * win.bounds.height
                    )
                    label = "(\(Int(xp.rounded()))%, \(Int(yp.rounded()))%)"
                } else {
                    throw VoiceFailure("Shift-click requires anchor_id or x_pct/y_pct.")
                }
                let exp = AgentPointer.exposure(pid: pid, bounds: win.bounds, id: win.id)
                guard win.bounds.contains(pt), exp?.contains(CGRect(x: pt.x - 1, y: pt.y - 1, width: 2, height: 2)) == true else {
                    throw VoiceFailure("Shift-click target \(label) is covered or outside \(appName).")
                }
                self.cursorOverlay?.indicateAction(to: .screen(pt, surface: .init(id: win.id, pid: pid)), activity: .press)
                let beforePB = NSPasteboard.general.changeCount
                let ok = ScreenAndInput.click(at: pt, flags: .maskShift)
                guard ok else { throw VoiceFailure("Couldn’t Shift-click \(label) in \(appName).") }
                try? await Task.sleep(for: .milliseconds(80))
                let afterPB = NSPasteboard.general.changeCount
                if afterPB != beforePB {
                    let chars = NSPasteboard.general.string(forType: .string)?.count ?? 0
                    CCTrace.event("agent.clipboard_drag", ["changed": 1, "chars": chars, "shift": 1])
                    return "Extended selection to \(label) in \(appName) (clipboard auto-copied: \(chars) chars)."
                }
                return "Extended selection to \(label) in \(appName)."
            }

        case .drag(let fx, let fy, let tx, let ty, let fromAnchorID, let fromControlID, let toAnchorID, let toControlID, let dragMode):
            let app = try verifyBoundForeground(snapshot: snapshot)
            let pid = app.processIdentifier
            let appName = app.localizedName ?? "app"
            voice.releasePanelFocus?()
            if !app.isActive {
                if #available(macOS 14, *) { NSApp.yieldActivation(to: app) }
                app.activate(options: [])
            }
            try await Task.sleep(for: .milliseconds(60))
            pages.scene.refresh()
            return try await ActionCoordinator.shared.perform {
                let win = self.world.model.frontWindow?.pid == pid ? self.world.model.frontWindow : nil
                if let expectedWin = snapshot.frontWindowID, let win, win.id != expectedWin {
                    throw VoiceFailure("Active window in \(appName) changed since observation. Re-observing.")
                }
                let deskBounds = CGDisplayBounds(CGMainDisplayID())
                let deskExp = AgentPointer.desktopExposure(displayBounds: deskBounds)
                let winExp = win.flatMap { AgentPointer.exposure(pid: pid, bounds: $0.bounds, id: $0.id) }
                let isTextSelectDrag = (dragMode == "select")
                    || (fromAnchorID != nil && toAnchorID != nil
                        && appName.caseInsensitiveCompare("Finder") != .orderedSame
                        && !(ocr.first(where: { $0.id == fromAnchorID })?.scope == "desktop")
                        && !(ocr.first(where: { $0.id == toAnchorID })?.scope == "desktop"))
                func resolveEndpoint(anchorID: Int?, controlID: String?, pctX: Double, pctY: Double, roleName: String, edge: String) throws -> (point: CGPoint, label: String, onDesktop: Bool) {
                    if let aid = anchorID {
                        guard let hit = ocr.first(where: { $0.id == aid }) else {
                            throw VoiceFailure("Drag \(roleName) anchor #\(aid) is not in the current turn’s screen_text — call read_screen (scope:\"window\" or \"desktop\") or use a live control_id from controls, then retry drag.")
                        }
                        let isDesk = (hit.scope == "desktop") || (hit.pos?.hasPrefix("desktop") == true)
                        var pt = CGPoint(x: hit.x, y: hit.y)
                        if isTextSelectDrag, !isDesk, let win {
                            if edge == "start", let x1 = hit.x1 {
                                pt.x = max(win.bounds.minX + 2, CGFloat(x1 - 2))
                            } else if edge == "end", let x2 = hit.x2 {
                                pt.x = min(win.bounds.maxX - 2, CGFloat(x2 + 4))
                            }
                        }
                        let ptRect = CGRect(x: pt.x - 1, y: pt.y - 1, width: 2, height: 2)
                        if isDesk {
                            guard deskExp.contains(ptRect) else {
                                throw VoiceFailure("Desktop drag \(roleName) “\(hit.text)” is covered. Re-observing.")
                            }
                            return (pt, hit.text, true)
                        } else {
                            guard let win, win.bounds.contains(pt), winExp?.contains(ptRect) == true else {
                                throw VoiceFailure("Drag \(roleName) “\(hit.text)” is covered or outside \(appName).")
                            }
                            return (pt, hit.text, false)
                        }
                    }
                    if let cid = controlID {
                        guard let ctrl = snapshot.controls.first(where: { $0.id == cid }), ctrl.x > 0 || ctrl.y > 0 else {
                            throw VoiceFailure("Drag \(roleName) control \(cid) is not visible.")
                        }
                        let pt = CGPoint(x: ctrl.x, y: ctrl.y)
                        let ptRect = CGRect(x: pt.x - 1, y: pt.y - 1, width: 2, height: 2)
                        guard let win, win.bounds.contains(pt), winExp?.contains(ptRect) == true else {
                            throw VoiceFailure("Drag \(roleName) “\(ctrl.label)” is covered or outside \(appName).")
                        }
                        return (pt, ctrl.label, false)
                    }
                    guard let win else { throw VoiceFailure("No active \(appName) window found for percentage drag.") }
                    let pt = CGPoint(
                        x: win.bounds.minX + (pctX / 100.0) * win.bounds.width,
                        y: win.bounds.minY + (pctY / 100.0) * win.bounds.height
                    )
                    let ptRect = CGRect(x: pt.x - 1, y: pt.y - 1, width: 2, height: 2)
                    guard win.bounds.contains(pt), winExp?.contains(ptRect) == true else {
                        throw VoiceFailure("Drag \(roleName) point is covered or outside \(appName).")
                    }
                    return (pt, "(\(Int(pctX.rounded()))%, \(Int(pctY.rounded()))%)", false)
                }

                let src = try resolveEndpoint(anchorID: fromAnchorID, controlID: fromControlID, pctX: fx, pctY: fy, roleName: "source", edge: "start")
                let dst = try resolveEndpoint(anchorID: toAnchorID, controlID: toControlID, pctX: tx, pctY: ty, roleName: "destination", edge: "end")
                // Generic AX icon-container refinement (skipped for text-selection drags): when dragging
                // onto an OCR caption below a folder icon, target the icon graphic center.
                let refinedEnd: CGPoint = {
                    guard !isTextSelectDrag, toAnchorID != nil, AXIsProcessTrusted() else { return dst.point }
                    let sys = AXUIElementCreateSystemWide()
                    AXUIElementSetMessagingTimeout(sys, 0.08)
                    var hitEl: AXUIElement?
                    guard AXUIElementCopyElementAtPosition(sys, Float(dst.point.x), Float(dst.point.y), &hitEl) == .success,
                          let el = hitEl else { return dst.point }
                    func axFrame(_ e: AXUIElement) -> CGRect? {
                        var posVal: CFTypeRef?, sizeVal: CFTypeRef?
                        guard AXUIElementCopyAttributeValue(e, kAXPositionAttribute as CFString, &posVal) == .success,
                              AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &sizeVal) == .success,
                              let pv = posVal, CFGetTypeID(pv) == AXValueGetTypeID(),
                              let sv = sizeVal, CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
                        var p = CGPoint.zero, s = CGSize.zero
                        guard AXValueGetValue(pv as! AXValue, .cgPoint, &p),
                              AXValueGetValue(sv as! AXValue, .cgSize, &s),
                              s.width > 0, s.height > 0 else { return nil }
                        return CGRect(origin: p, size: s)
                    }
                    var roleVal: CFTypeRef?
                    let hitRole = (AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleVal) == .success ? roleVal as? String : nil) ?? ""
                    // If OCR landed on the text caption below an icon, inspect its immediate parent icon container.
                    var candidateEl = el
                    if hitRole == kAXStaticTextRole || hitRole == kAXTextFieldRole {
                        var parVal: CFTypeRef?
                        if AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &parVal) == .success,
                           let par = parVal, CFGetTypeID(par) == AXUIElementGetTypeID() {
                            candidateEl = (par as! AXUIElement)
                        }
                    }
                    if let f = axFrame(candidateEl),
                       f.width >= 32 && f.width <= 180 && f.height >= 44 && f.height <= 160 {
                        // Upper-middle of a compact icon+label container lands squarely on the icon graphic!
                        let iconCenter = CGPoint(x: f.midX, y: f.minY + f.height * 0.38)
                        let icRect = CGRect(x: iconCenter.x - 1, y: iconCenter.y - 1, width: 2, height: 2)
                        if dst.onDesktop {
                            if deskExp.contains(icRect) { return iconCenter }
                        } else if let win, win.bounds.contains(iconCenter), winExp?.contains(icRect) == true {
                            return iconCenter
                        }
                    }
                    return dst.point
                }()
                guard hypot(src.point.x - refinedEnd.x, src.point.y - refinedEnd.y) >= 10.0 else {
                    throw VoiceFailure("Refused zero-length drag from “\(src.label)” to “\(dst.label)” (same screen location).")
                }
                if let win, !src.onDesktop {
                    self.cursorOverlay?.indicateAction(to: .screen(src.point, surface: .init(id: win.id, pid: pid)), activity: .move)
                }
                try? await Task.sleep(for: .milliseconds(120))
                let dragStart = src.point
                let dragEnd = refinedEnd
                let hoverMs = isTextSelectDrag ? 0 : 340
                let canUseTUIBlockBypass = isTextSelectDrag
                    && (snapshot.appProfile == "terminal" || (snapshot.environment.readability != "readable" && snapshot.controls.count <= 12))
                let beforeDragPB = isTextSelectDrag ? NSPasteboard.general.changeCount : 0
                // Stage 1: native plain drag first (respects split-pane clipping in Rex/Herdr/editors
                // with zero sidebar bleed and auto-copies cleanly when TUI mouse reporting is off).
                let ok = await Task.detached(priority: .userInitiated) {
                    ScreenAndInput.drag(from: dragStart, to: dragEnd, steps: 24, hoverMs: hoverMs, flags: [])
                }.value
                if let win, !dst.onDesktop {
                    self.cursorOverlay?.indicateAction(to: .screen(refinedEnd, surface: .init(id: win.id, pid: pid)), activity: .press)
                }
                guard ok else { throw VoiceFailure("Couldn’t drag “\(src.label)” to “\(dst.label)”.") }
                if let win { self.world.invalidateWindow(pid: pid, windowID: win.id) }
                if isTextSelectDrag {
                    try? await Task.sleep(for: .milliseconds(80))
                    var afterDragPB = NSPasteboard.general.changeCount
                    var usedBlockBypass = false
                    // Stage 2 (generic TUI mouse-reporting fallback): if plain drag didn't auto-copy
                    // on a terminal/low-control surface, test a non-mutating Cmd+C; if clipboard STILL
                    // didn't change, the foreground TUI consumed plain mouse events — retry with
                    // Shift+Option rectangular block drag bounded strictly to the target pane column
                    // so we bypass TUI mouse reporting WITHOUT wrapping across any left sidebar!
                    if afterDragPB == beforeDragPB && canUseTUIBlockBypass {
                        _ = Self.sendHotkey(["cmd", "c"])
                        try? await Task.sleep(for: .milliseconds(80))
                        afterDragPB = NSPasteboard.general.changeCount
                        if afterDragPB == beforeDragPB {
                            usedBlockBypass = true
                            let minY = min(dragStart.y, dragEnd.y) - 10
                            let maxY = max(dragStart.y, dragEnd.y) + 10
                            let paneLeft = min(dragStart.x, dragEnd.x)
                            let maxLineX2 = ocr
                                .filter { item in
                                    let iy = CGFloat(item.y)
                                    let ix1 = CGFloat(item.x1 ?? item.x)
                                    return iy >= minY && iy <= maxY && ix1 >= paneLeft - 40
                                }
                                .compactMap { $0.x2 }
                                .max()
                            let blockStart = CGPoint(x: paneLeft, y: dragStart.y)
                            let blockEndX: CGFloat = {
                                let candidate = max(dragEnd.x, maxLineX2.map { CGFloat($0 + 6) } ?? dragEnd.x)
                                if let win { return min(win.bounds.maxX - 4, candidate) }
                                return candidate
                            }()
                            let blockEnd = CGPoint(x: blockEndX, y: dragEnd.y)
                            _ = await Task.detached(priority: .userInitiated) {
                                ScreenAndInput.drag(from: blockStart, to: blockEnd, steps: 24, hoverMs: 0, flags: [.maskShift, .maskAlternate])
                            }.value
                            try? await Task.sleep(for: .milliseconds(80))
                            afterDragPB = NSPasteboard.general.changeCount
                            if afterDragPB == beforeDragPB {
                                _ = Self.sendHotkey(["cmd", "c"])
                                try? await Task.sleep(for: .milliseconds(80))
                                afterDragPB = NSPasteboard.general.changeCount
                            }
                        }
                    }
                    let rangeLabel: String = {
                        if let fa = fromAnchorID, let ta = toAnchorID { return "#\(fa) → #\(ta)" }
                        return "selected text"
                    }()
                    if afterDragPB != beforeDragPB {
                        let chars = NSPasteboard.general.string(forType: .string)?.count ?? 0
                        CCTrace.event("agent.clipboard_drag", ["changed": 1, "chars": chars, "shift": usedBlockBypass ? 1 : 0, "block": usedBlockBypass ? 1 : 0])
                        return "Drag-selected \(rangeLabel) in \(appName) (clipboard copied: \(chars) chars)."
                    }
                    return "Drag-selected \(rangeLabel) in \(appName)."
                }
                return "Dragged “\(src.label)” to “\(dst.label)”."
            }

        case .setSlider(let percent, let targetHint):
            let app = try verifyBoundForeground(snapshot: snapshot)
            let pid = app.processIdentifier
            let appName = app.localizedName ?? "app"
            voice.releasePanelFocus?()
            if !app.isActive {
                if #available(macOS 14, *) { NSApp.yieldActivation(to: app) }
                app.activate(options: [])
            }
            try await Task.sleep(for: .milliseconds(60))
            pages.scene.refresh()
            return try await ActionCoordinator.shared.perform {
                guard let win = self.world.model.frontWindow, win.pid == pid else {
                    throw VoiceFailure("No active \(appName) window found.")
                }
                var slider = Self.findExposedSlider(pid: pid, windowBounds: win.bounds, windowID: win.id, targetHint: targetHint)
                if slider == nil {
                    // Chromium/Electron browsers lazily withhold their internal AXWebArea DOM tree
                    // until AXEnhancedUserInterface / AXManualAccessibility is enabled on the app element.
                    if snapshot.appProfile == "browser" || snapshot.appProfile == "electron" {
                        let appEl = AXUIElementCreateApplication(pid)
                        _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
                        _ = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                    }
                    // Auto-hiding media players (web/native video) often hide their seek slider until hovered.
                    // Hover upper-center of the exposed window once to wake controls, then re-query AX.
                    let hoverPt = CGPoint(
                        x: win.bounds.minX + win.bounds.width * 0.42,
                        y: win.bounds.minY + win.bounds.height * 0.42
                    )
                    if AgentPointer.exposure(pid: pid, bounds: win.bounds, id: win.id)?.contains(CGRect(x: hoverPt.x - 1, y: hoverPt.y - 1, width: 2, height: 2)) == true {
                        _ = ScreenAndInput.move(to: hoverPt)
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                    slider = Self.findExposedSlider(pid: pid, windowBounds: win.bounds, windowID: win.id, targetHint: targetHint)
                }
                guard let slider else {
                    throw VoiceFailure("No exposed AXSlider found in \(appName) — do not guess blind click_at coordinates; use keyboard seek keys directly via press_key: [\"0\"] for start, [\"5\"] for 50%, [\"9\"] or [\"end\"] for end, [\"left\"]/[\"j\"] to seek back, [\"right\"]/[\"l\"] to seek forward (prefer press_key over look_at_screen).")
                }
                let clamped = max(0.0, min(100.0, percent))
                let frac = clamped / 100.0
                let beforeVal = Self.axNumericValue(slider.element, kAXValueAttribute)
                var setViaAX = false
                if let minV = slider.minVal, let maxV = slider.maxVal, maxV > minV {
                    var settable = DarwinBoolean(false)
                    if AXUIElementIsAttributeSettable(slider.element, kAXValueAttribute as CFString, &settable) == .success, settable.boolValue {
                        let newVal = minV + frac * (maxV - minV)
                        if AXUIElementSetAttributeValue(slider.element, kAXValueAttribute as CFString, NSNumber(value: newVal)) == .success {
                            try? await Task.sleep(for: .milliseconds(100))
                            let afterVal = Self.axNumericValue(slider.element, kAXValueAttribute)
                            if let b = beforeVal, let a = afterVal,
                               abs(newVal - b) > max(0.01, (maxV - minV) * 0.01),
                               abs(a - b) < max(0.001, (maxV - minV) * 0.002) {
                                // ARIA web sliders often accept AXSetAttributeValue without actually seeking.
                                setViaAX = false
                            } else {
                                setViaAX = true
                            }
                        }
                    }
                }
                // Click the exact horizontal/vertical track coordinate so web players (YouTube/HTML5)
                // that expose ARIA role="slider" without effective AXValue writes also seek cleanly.
                let trackPt: CGPoint
                if slider.frame.width >= slider.frame.height {
                    let inset = min(6.0, slider.frame.width * 0.04)
                    let usable = max(1.0, slider.frame.width - 2 * inset)
                    trackPt = CGPoint(x: slider.frame.minX + inset + frac * usable, y: slider.frame.midY)
                } else {
                    let inset = min(6.0, slider.frame.height * 0.04)
                    let usable = max(1.0, slider.frame.height - 2 * inset)
                    trackPt = CGPoint(x: slider.frame.midX, y: slider.frame.maxY - inset - frac * usable)
                }
                self.cursorOverlay?.indicateAction(to: .screen(trackPt, surface: .init(id: win.id, pid: pid)), activity: .press)
                if !setViaAX {
                    try? await Task.sleep(for: .milliseconds(120))
                    guard ScreenAndInput.click(at: trackPt) else {
                        throw VoiceFailure("Couldn’t click slider track in \(appName).")
                    }
                    try? await Task.sleep(for: .milliseconds(120))
                }
                self.world.invalidateWindow(pid: pid, windowID: win.id)
                let label = slider.label.isEmpty ? "slider" : "“\(slider.label)”"
                if let minV = slider.minVal, let maxV = slider.maxVal, maxV > minV,
                   let afterVal = Self.axNumericValue(slider.element, kAXValueAttribute) {
                    let actualPct = Int((((afterVal - minV) / (maxV - minV)) * 100.0).rounded())
                    if let b = beforeVal,
                       abs((minV + frac * (maxV - minV)) - b) > max(0.01, (maxV - minV) * 0.03),
                       abs(afterVal - b) < max(0.001, (maxV - minV) * 0.002) {
                        throw VoiceFailure("Clicked \(label) track in \(appName) but value stayed at \(actualPct)%. Focus the player and use keyboard seek keys (press_key [\"5\"] for 50% or [\"right\"]/[\"left\"]) or verify visually.")
                    }
                    return "Set \(label) to \(actualPct)% (requested \(Int(clamped.rounded()))%) in \(appName)."
                }
                return "Set \(label) to \(Int(clamped.rounded()))% in \(appName)."
            }

        case .typeText(let text, let submit, let replace):
            let app = try verifyBoundForeground(snapshot: snapshot)
            let appName = app.localizedName ?? "app"
            let pid = app.processIdentifier
            if Self.isSecureOrBlockedFocus(frontApp: app, windowTitle: snapshot.frontWindow, checkSecureField: true) {
                throw VoiceFailure("A password field or password manager is active — please enter that yourself.")
            }
            voice.releasePanelFocus?()
            if !app.isActive {
                if #available(macOS 14, *) { NSApp.yieldActivation(to: app) }
                app.activate(options: [])
            }
            try await Task.sleep(for: .milliseconds(80))
            pages.scene.refresh()
            if Self.isSecureOrBlockedFocus(frontApp: app, windowTitle: world.model.frontWindow?.title ?? snapshot.frontWindow, checkSecureField: true) {
                throw VoiceFailure("A password field or password manager is active — please enter that yourself.")
            }
            return try await ActionCoordinator.shared.perform {
                // In native browsers (Safari/Chrome) and Finder, refuse blind paste when no editable
                // text field is focused (prevents accidental typing into Finder lists during inspection,
                // while preserving real paste into terminals/Electron/editors per AGENTS.md Rule 3).
                if (snapshot.appProfile == "browser" || appName.caseInsensitiveCompare("Finder") == .orderedSame),
                   !Self.isFocusedEditableTextInput(pid: pid) {
                    throw VoiceFailure("No text field is focused in \(appName). Click the search or input field first.")
                }
                if let win = self.world.model.frontWindow, win.pid == pid {
                    let center = CGPoint(x: win.bounds.midX, y: win.bounds.midY)
                    self.cursorOverlay?.indicateAction(to: .screen(center, surface: .init(id: win.id, pid: pid)), activity: .edit)
                }
                let ok = await Self.pasteText(text, submit: submit, replace: replace, pid: pid)
                guard ok else { throw VoiceFailure("Couldn’t type into \(appName).") }
                if let win = self.world.model.frontWindow, win.pid == pid {
                    self.world.invalidateWindow(pid: pid, windowID: win.id)
                }
                return submit ? "Typed and submitted in \(appName)." : "Typed into \(appName)."
            }

        case .pressKey(let keys, let count):
            let app = try verifyBoundForeground(snapshot: snapshot)
            let pid = app.processIdentifier
            let appName = app.localizedName ?? "app"
            let repeatCount = max(1, min(10, count))
            voice.releasePanelFocus?()
            try await Task.sleep(for: .milliseconds(40))
            return try await ActionCoordinator.shared.perform {
                if AgentPointer.hasSheetOrDialog(pid: pid) {
                    let modalSnap = AgentWorldSnapshot(
                        frontApp: appName,
                        appProfile: snapshot.appProfile,
                        frontWindow: snapshot.frontWindow,
                        environment: .init(
                            readability: snapshot.environment.readability,
                            embeddedSurface: snapshot.environment.embeddedSurface,
                            hasSheetOrDialog: true
                        ),
                        tabs: [],
                        controls: snapshot.controls,
                        runningApps: [],
                        installedApps: []
                    )
                    if let violation = VoiceAgentLoop.modalScopeViolation(call: .pressKey(keys: keys, count: count), snapshot: modalSnap) {
                        throw VoiceFailure(violation)
                    }
                }
                let isCopyCombo = repeatCount == 1 && AgentToolCall.canonicalKeys(keys) == ["cmd", "c"]
                let beforePasteboardCount = isCopyCombo ? NSPasteboard.general.changeCount : 0
                for i in 0..<repeatCount {
                    guard Self.sendHotkey(keys) else {
                        throw VoiceFailure("Unsupported or failed key combination: \(keys.joined(separator: "+")).")
                    }
                    if i + 1 < repeatCount {
                        try? await Task.sleep(for: .milliseconds(60))
                    }
                }
                if let win = self.world.model.frontWindow, win.pid == pid {
                    self.world.invalidateWindow(pid: pid, windowID: win.id)
                }
                if isCopyCombo {
                    try? await Task.sleep(for: .milliseconds(120))
                    let afterCount = NSPasteboard.general.changeCount
                    let changed = afterCount != beforePasteboardCount
                    let copiedChars = changed ? (NSPasteboard.general.string(forType: .string)?.count ?? 0) : 0
                    CCTrace.event("agent.clipboard_copy", ["changed": changed ? 1 : 0, "chars": copiedChars])
                    return changed
                        ? "Pressed cmd+c in \(appName) (clipboard updated: \(copiedChars) chars)."
                        : "Pressed cmd+c in \(appName) (clipboard unchanged — selection may be empty)."
                }
                let suffix = repeatCount > 1 ? " ×\(repeatCount)" : ""
                return "Pressed \(keys.joined(separator: "+"))\(suffix) in \(appName)."
            }

        case .pressMenu(let path):
            let app = try verifyBoundForeground(snapshot: snapshot)
            let pid = app.processIdentifier
            let appName = app.localizedName ?? "app"
            voice.releasePanelFocus?()
            return try await ActionCoordinator.shared.perform {
                if AgentPointer.hasSheetOrDialog(pid: pid) {
                    throw VoiceFailure("Blocked by open dialog/sheet in \(appName): parent menu “\(path.joined(separator: " → "))” cannot receive input until the dialog is resolved.")
                }
                _ = try DesktopDirectory.pressMenuItem(pid: pid, path: path, allowConfirmed: confirmed)
                if let win = self.world.model.frontWindow, win.pid == pid {
                    self.world.invalidateWindow(pid: pid, windowID: win.id)
                }
                return "Executed “\(path.joined(separator: " → "))” in \(appName)."
            }

        case .scroll(let dir, let amount):
            let app = try verifyBoundForeground(snapshot: snapshot)
            let appName = app.localizedName ?? "app"
            voice.releasePanelFocus?()
            return try await ActionCoordinator.shared.perform {
                let win = self.world.model.frontWindow
                if amount == "bottom" || amount == "top" {
                    let keys = amount == "bottom" ? ["cmd", "down"] : ["cmd", "up"]
                    guard Self.sendHotkey(keys) else {
                        throw VoiceFailure("Couldn’t jump to \(amount) of \(appName).")
                    }
                    return "Jumped to \(amount) of \(appName)."
                }
                // Respect the user's cursor if it is already inside the active window
                // (so hovering a sidebar or specific split pane scrolls THAT pane).
                let targetPoint: CGPoint? = {
                    guard let win else { return ScreenAndInput.mouseLocation() }
                    if let cur = ScreenAndInput.mouseLocation(), win.bounds.insetBy(dx: 8, dy: 8).contains(cur) {
                        return cur
                    }
                    let center = CGPoint(x: win.bounds.midX, y: win.bounds.midY)
                    _ = ScreenAndInput.move(to: center)
                    return center
                }()
                if let win, let pt = targetPoint {
                    let act: AgentPointer.Activity = dir == "up" ? .up : (dir == "left" ? .left : (dir == "right" ? .right : .down))
                    self.cursorOverlay?.indicateAction(to: .screen(pt, surface: .init(id: win.id, pid: win.pid)), activity: act)
                }
                let refHeight = Double(win?.bounds.height ?? 760)
                let refWidth = Double(win?.bounds.width ?? 1100)
                let fraction: Double
                switch amount {
                case "small": fraction = 0.22
                case "page":  fraction = 0.85
                default:      fraction = 0.55
                }
                let totalPx: Int32
                if dir == "up" || dir == "down" {
                    totalPx = Int32(max(140, min(900, (refHeight * fraction).rounded())))
                } else {
                    totalPx = Int32(max(140, min(700, (refWidth * fraction * 0.6).rounded())))
                }
                // Deliver smooth trackpad-scale pixel scroll bursts (~50 px/tick, 10 ms apart).
                let steps = max(4, min(14, Int((Double(totalPx) / 52.0).rounded())))
                let stepMag = max(24, totalPx / Int32(steps))
                let dy: Int32 = dir == "up" ? stepMag : (dir == "down" ? -stepMag : 0)
                let dx: Int32 = dir == "left" ? stepMag : (dir == "right" ? -stepMag : 0)
                for i in 0..<steps {
                    guard ScreenAndInput.scroll(dx: dx, dy: dy) else {
                        throw VoiceFailure("Couldn’t scroll \(dir).")
                    }
                    if i + 1 < steps {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                }
                return "Scrolled \(dir) in \(appName)."
            }

        case .autoScroll(let action, let dir, let speed):
            if action == "stop" {
                if voice.isAutoScrolling {
                    voice.stopAutoScroll(silent: true)
                    return "Stopped scrolling."
                }
                return "Not currently scrolling."
            }
            if (action == "faster" || action == "slower"), voice.isAutoScrolling {
                return voice.adjustAutoScroll(action: action)
            }
            let app = try verifyBoundForeground(snapshot: snapshot)
            let appName = app.localizedName ?? "app"
            voice.releasePanelFocus?()
            let win = self.world.model.frontWindow
            let effectiveSpeed = action == "faster" ? "fast" : (action == "slower" ? "slow" : speed)
            return voice.startAutoScroll(
                pid: app.processIdentifier,
                appName: appName,
                windowBounds: win?.bounds,
                direction: dir,
                speed: effectiveSpeed
            )

        case .clipboardSet(let text):
            let pb = NSPasteboard.general
            pb.clearContents()
            guard pb.setString(text, forType: .string) else {
                throw VoiceFailure("Couldn’t copy text to clipboard.")
            }
            return "Copied to clipboard."

        case .wait, .readScreen, .readDesktop, .lookAtScreen, .scanFrames, .askUser, .reply, .ignore:
            return ""
        }
    }

    /// Checks whether the active app's focused AX element is actually an editable text input
    /// so `replace: true` (`⌘A`) never selects the entire web page body when a search field isn't focused.
    private static func isFocusedEditableTextInput(pid: pid_t) -> Bool {
        let appAX = AXUIElementCreateApplication(pid)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appAX, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef, CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            return false
        }
        let el = focused as! AXUIElement
        var roleRef: CFTypeRef?
        var subroleRef: CFTypeRef?
        var descRef: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef)
        _ = AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &subroleRef)
        _ = AXUIElementCopyAttributeValue(el, kAXRoleDescriptionAttribute as CFString, &descRef)
        let role = (roleRef as? String) ?? ""
        let subrole = (subroleRef as? String) ?? ""
        let desc = ((descRef as? String) ?? "").lowercased()
        if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) { return true }
        if subrole == "AXSearchField" { return true }
        if role != "AXWebArea" && (desc.contains("text field") || desc.contains("search")) { return true }
        return false
    }

    private static func pasteText(_ text: String, submit: Bool, replace: Bool = false, pid: pid_t = 0) async -> Bool {
        let pb = NSPasteboard.general
        let saved = pb.string(forType: .string)
        pb.clearContents()
        guard pb.setString(text, forType: .string) else { return false }
        if replace, pid == 0 || isFocusedEditableTextInput(pid: pid) {
            _ = sendHotkey(["cmd", "a"])
            try? await Task.sleep(for: .milliseconds(40))
        }
        let pasted = sendHotkey(["cmd", "v"])
        try? await Task.sleep(for: .milliseconds(80))
        if submit && pasted {
            _ = sendHotkey(["return"])
        }
        if let saved {
            try? await Task.sleep(for: .milliseconds(60))
            pb.clearContents()
            pb.setString(saved, forType: .string)
        }
        return pasted
    }

    private static func sendHotkey(_ keys: [String]) -> Bool {
        var flags: CGEventFlags = []
        var keyName: String?
        for raw in keys {
            switch raw.lowercased() {
            case "cmd", "command": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: keyName = raw.lowercased()
            }
        }
        let map: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
            "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31,
            "u": 32, "[": 33, "i": 34, "p": 35, "return": 36, "enter": 36, "l": 37, "j": 38, "k": 40,
            ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "backspace": 51, "delete": 51,
            "escape": 53, "esc": 53, "home": 115, "page_up": 116, "pageup": 116,
            "end": 119, "page_down": 121, "pagedown": 121,
            "left": 123, "right": 124, "down": 125, "up": 126,
        ]
        guard let name = keyName, let code = map[name],
              let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
        else { return false }
        // macOS Mission Control / Spaces shortcuts (Ctrl+Left/Right/Up) require the
        // hardware arrow flags (.maskSecondaryFn + .maskNumericPad) on CGEvent.
        if ["left", "right", "up", "down", "home", "end", "page_up", "pageup", "page_down", "pagedown"].contains(name) {
            flags.insert(.maskSecondaryFn)
            flags.insert(.maskNumericPad)
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    /// Walks the active window's AX tree (bounded BFS) to locate an exposed `AXSlider`
    /// (media seek bar, timeline scrubber, volume/zoom slider), preferring a label match
    /// when `targetHint` is supplied, otherwise the widest horizontal slider.
    private static func axNumericValue(_ el: AXUIElement, _ attr: String) -> Double? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let n = v as? NSNumber else { return nil }
        return n.doubleValue
    }

    private static func findExposedSlider(
        pid: pid_t,
        windowBounds: CGRect,
        windowID: CGWindowID,
        targetHint: String?
    ) -> (element: AXUIElement, label: String, frame: CGRect, minVal: Double?, maxVal: Double?)? {
        let appEl = AXUIElementCreateApplication(pid)
        var winVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
              let winRef = winVal, CFGetTypeID(winRef) == AXUIElementGetTypeID() else { return nil }
        let root = winRef as! AXUIElement
        let exposure = AgentPointer.exposure(pid: pid, bounds: windowBounds, id: windowID)

        func axStr(_ el: AXUIElement, _ attr: String) -> String? {
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let s = v as? String else { return nil }
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        func axFrame(_ el: AXUIElement) -> CGRect? {
            var posRef: CFTypeRef?, sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
                  AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
                  let pRef = posRef, let sRef = sizeRef,
                  CFGetTypeID(pRef) == AXValueGetTypeID(), CFGetTypeID(sRef) == AXValueGetTypeID() else { return nil }
            var pt = CGPoint.zero, sz = CGSize.zero
            guard AXValueGetValue(pRef as! AXValue, .cgPoint, &pt),
                  AXValueGetValue(sRef as! AXValue, .cgSize, &sz),
                  sz.width > 4, sz.height > 2 else { return nil }
            return CGRect(origin: pt, size: sz)
        }

        let startTime = CACurrentMediaTime()
        let timeBudget = 0.08
        let budget = 2500
        let skipRoles: Set<String> = ["AXMenuBar", "AXMenu", "AXMenuBarItem", "AXToolbar"]
        // Two-queue priority BFS: inspect AXWebArea / AXScrollArea content before browser/app chrome.
        var priorityQueue: [AXUIElement] = []
        var normalQueue: [AXUIElement] = [root]
        var pCursor = 0
        var nCursor = 0
        var visited = 0
        var found: [(element: AXUIElement, label: String, frame: CGRect, minVal: Double?, maxVal: Double?)] = []

        while visited < budget && (CACurrentMediaTime() - startTime) < timeBudget {
            let el: AXUIElement
            if pCursor < priorityQueue.count {
                el = priorityQueue[pCursor]; pCursor += 1
            } else if nCursor < normalQueue.count {
                el = normalQueue[nCursor]; nCursor += 1
            } else {
                break
            }
            visited += 1
            let role = axStr(el, kAXRoleAttribute) ?? ""
            if skipRoles.contains(role) { continue }
            let minV = Self.axNumericValue(el, kAXMinValueAttribute)
            let maxV = Self.axNumericValue(el, kAXMaxValueAttribute)
            let isSlider = role == "AXSlider" || (role == "AXValueIndicator" && minV != nil && maxV != nil)
            if isSlider, let frame = axFrame(el), windowBounds.intersects(frame) {
                let mid = CGPoint(x: frame.midX, y: frame.midY)
                if exposure == nil || exposure?.contains(CGRect(x: mid.x - 1, y: mid.y - 1, width: 2, height: 2)) == true {
                    let label = axStr(el, kAXDescriptionAttribute) ?? axStr(el, kAXTitleAttribute) ?? axStr(el, kAXHelpAttribute) ?? ""
                    found.append((el, label, frame, minV, maxV))
                }
            }
            var kidsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kidsRef) == .success,
               let kids = kidsRef as? [AXUIElement] {
                let totalQueued = priorityQueue.count + normalQueue.count
                for kid in kids where totalQueued < budget * 2 {
                    let kRole = axStr(kid, kAXRoleAttribute) ?? ""
                    if skipRoles.contains(kRole) { continue }
                    if kRole == "AXWebArea" || kRole == "AXScrollArea" || kRole == "AXSlider" {
                        priorityQueue.append(kid)
                    } else {
                        normalQueue.append(kid)
                    }
                }
            }
        }
        guard !found.isEmpty else { return nil }
        if let hint = targetHint, !hint.isEmpty {
            let needle = VoiceEndpoint.words(hint)
            if let matched = found.first(where: {
                let lw = VoiceEndpoint.words($0.label)
                return !lw.isEmpty && (lw.contains(needle) || needle.contains(lw))
            }) {
                return matched
            }
        }
        // Prefer widest horizontal slider (media seek/timeline bars are wide horizontal sliders).
        return found.max { a, b in a.frame.width < b.frame.width }
    }

    /// True when macOS Secure Input is active, the frontmost app is a password manager/vault,
    /// or the system-wide focused AX element belongs to a password manager (e.g. non-activating
    /// Quick Access / autofill popover) or is an `AXSecureTextField`.
    private static func isSecureOrBlockedFocus(
        frontApp: NSRunningApplication?,
        windowTitle: String?,
        checkSecureField: Bool
    ) -> Bool {
        if IsSecureEventInputEnabled() { return true }
        if let frontApp, SecretRedactor.isPasswordManager(
            bundleID: frontApp.bundleIdentifier,
            appName: frontApp.localizedName,
            windowTitle: windowTitle
        ) {
            return true
        }
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focused = focusedRef, CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            return false
        }
        let el = focused as! AXUIElement
        var focusedPID: pid_t = 0
        if AXUIElementGetPid(el, &focusedPID) == .success, focusedPID != 0,
           let owner = NSRunningApplication(processIdentifier: focusedPID),
           SecretRedactor.isPasswordManager(bundleID: owner.bundleIdentifier, appName: owner.localizedName) {
            return true
        }
        if checkSecureField {
            var roleRef: CFTypeRef?, subroleRef: CFTypeRef?
            let role = (AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef) == .success) ? (roleRef as? String) : nil
            let subrole = (AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &subroleRef) == .success) ? (subroleRef as? String) : nil
            if role == kAXSecureTextFieldSubrole || subrole == kAXSecureTextFieldSubrole {
                return true
            }
        }
        return false
    }

    /// Walks the active window's AX tree (bounded BFS) to locate password/secret input fields
    /// (`AXSecureTextField` or password/passcode/API-key/card text fields) for local redaction.
    private static func findSensitiveAXRects(pid: pid_t, windowBounds: CGRect) -> [CGRect] {
        let appEl = AXUIElementCreateApplication(pid)
        var winVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &winVal) == .success,
              let winRef = winVal, CFGetTypeID(winRef) == AXUIElementGetTypeID() else { return [] }
        let root = winRef as! AXUIElement

        func axStr(_ el: AXUIElement, _ attr: String) -> String {
            var v: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let s = v as? String else { return "" }
            return s
        }
        func axFrame(_ el: AXUIElement) -> CGRect? {
            var posRef: CFTypeRef?, sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
                  AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
                  let pRef = posRef, let sRef = sizeRef,
                  CFGetTypeID(pRef) == AXValueGetTypeID(), CFGetTypeID(sRef) == AXValueGetTypeID() else { return nil }
            var pt = CGPoint.zero, sz = CGSize.zero
            guard AXValueGetValue(pRef as! AXValue, .cgPoint, &pt),
                  AXValueGetValue(sRef as! AXValue, .cgSize, &sz),
                  sz.width > 4, sz.height > 4 else { return nil }
            return CGRect(origin: pt, size: sz)
        }

        let sensitiveFieldHints = ["password", "passcode", "secret", "api key", "token", "cvv", "credit card", "card number", "ssn"]
        var queue: [AXUIElement] = [root]
        var cursor = 0
        let budget = 400
        var rects = [CGRect]()

        while cursor < queue.count && cursor < budget {
            let el = queue[cursor]
            cursor += 1
            let role = axStr(el, kAXRoleAttribute)
            let subrole = axStr(el, kAXSubroleAttribute)
            let isSecure = role == "AXSecureTextField" || subrole == "AXSecureTextField"
            var isSensitiveField = isSecure
            if !isSensitiveField && (role == "AXTextField" || role == "AXTextArea") {
                let meta = (axStr(el, kAXDescriptionAttribute) + " " + axStr(el, kAXTitleAttribute) + " " + axStr(el, kAXPlaceholderValueAttribute)).lowercased()
                if sensitiveFieldHints.contains(where: { meta.contains($0) }) {
                    isSensitiveField = true
                }
            }
            if isSensitiveField, let frame = axFrame(el), windowBounds.intersects(frame) {
                rects.append(frame)
            }
            var kidsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kidsRef) == .success,
               let kids = kidsRef as? [AXUIElement] {
                for kid in kids where queue.count < budget { queue.append(kid) }
            }
        }
        return rects
    }

    /// Fast (<20 ms) local Vision OCR pass to redact API keys, JWTs, credit card numbers,
    /// SSNs, and password bullet masks visible in pixels (e.g. inside terminals or web pages).
    private static func findSensitiveOCRRects(in image: CGImage, imageBounds: CGRect) -> [CGRect] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .fast
        req.usesLanguageCorrection = false
        guard (try? VNImageRequestHandler(cgImage: image, options: [:]).perform([req])) != nil,
              let results = req.results, !results.isEmpty else { return [] }
        var rects = [CGRect]()
        for obs in results {
            guard let text = obs.topCandidates(1).first?.string,
                  SecretRedactor.containsSensitiveSecret(text) else { continue }
            let bb = obs.boundingBox
            let rect = CGRect(
                x: imageBounds.minX + bb.minX * imageBounds.width,
                y: imageBounds.minY + (1.0 - bb.maxY) * imageBounds.height,
                width: bb.width * imageBounds.width,
                height: bb.height * imageBounds.height
            )
            rects.append(rect)
        }
        return rects
    }

}
