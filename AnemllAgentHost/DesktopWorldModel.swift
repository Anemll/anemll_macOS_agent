import AppKit

/// The panel owns a single world store. A separate layout revision changes
/// only when the desktop moves, not on every read of the same window.
@MainActor
final class PanelDesktopScene {
    let world = DesktopWorldStore()
    typealias Window = DesktopWorldModel.WindowNode
    var windows: [Window] { world.model.currentSpaceWindows }
    var displays: [DesktopWorldModel.DisplayNode] { world.model.displays }
    // Hidden window title changes do not invalidate a display frame.
    // Use ordered visible identities and geometry for capture validation.
    struct Surface: Equatable {
        let pid: pid_t
        let id: CGWindowID
        let bounds: CGRect
        let visibility: DesktopWorldModel.WindowVisibility
    }
    var visibleLayout: [Surface] {
        world.model.visibleWindows.map { Surface(pid:$0.pid,id:$0.id,bounds:$0.bounds,visibility:$0.visibility) }
    }
    private(set) var revision = 0
    private var signature: Int?
    private var watcher: Task<Void,Never>?
    private var debounceTask: Task<Void,Never>?
    private var observers = [NSObjectProtocol]()
    var onReset: (() -> Void)?

    /// Coalesces rapid AX / NSWorkspace notifications into a single lightweight refresh
    /// (~60 ms) so Space/app/window changes reflect immediately without thrashing MainActor.
    private func scheduleRefresh() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(60))
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    func refresh() {
        world.refreshLayout()
        let nodes = windows
        var stamp = Hasher()
        stamp.combine(world.model.currentSpaceEpoch)
        stamp.combine(world.model.memory.frontPID)
        for node in nodes {
            stamp.combine(node.pid)
            stamp.combine(node.id)
            stamp.combine(node.bounds.debugDescription)
            stamp.combine(node.title)
            stamp.combine(node.displayID)
        }
        let next = stamp.finalize()
        if signature != next {
            signature = next
            revision &+= 1
            CCTrace.event("scene.changed",["revision":revision,"windows":nodes.count,"off_screen":world.model.offSpaceWindows.count,
                "space":Int(truncatingIfNeeded:world.model.currentSpaceEpoch)])
        }
    }

    func locate(_ query:String) -> String? {
        let words = Set(VoiceEndpoint.words(query).split(separator:" "))
        guard !words.isEmpty else { return nil }
        for window in windows + world.model.offSpaceWindows {
            guard window.tabKnowledge(in:world.model.currentSpaceEpoch,watched:false) != .unknown, let tabs = window.tabs,
                  tabs.titles.contains(where:{ words.isSubset(of:Set(VoiceEndpoint.words($0).split(separator:" "))) })
            else { continue }
            let age = max(0,tabs.observedAt.duration(to:.now).components.seconds)
            if !window.visibility.isVisibleToUser {
                return "Last seen \(age)s ago in \(window.appName). It’s off screen or covered. I need a fresh view."
            }
            let place = window.displayPosition.map { " on the \($0) display" } ?? ""
            return "Last seen \(age)s ago in \(window.appName)\(place). I need a fresh view to verify it."
        }
        return nil
    }

    func observe(_ enabled:Bool) {
        if !enabled {
            watcher?.cancel()
            watcher = nil
            debounceTask?.cancel()
            debounceTask = nil
            for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
            observers.removeAll()
            world.onIncrementalChange = nil
            world.stopObserving()
            world.invalidate()
            signature = nil
            revision &+= 1
            onReset?()
            return
        }
        guard watcher == nil else { return }
        world.onIncrementalChange = { [weak self] in
            self?.scheduleRefresh()
        }
        world.startObserving()
        refresh()
        let immediateRefreshEvents: [NSNotification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
        ]
        for event in immediateRefreshEvents {
            let observer = NSWorkspace.shared.notificationCenter.addObserver(forName:event,object:nil,queue:.main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            }
            observers.append(observer)
        }
        for event in [NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.screensDidSleepNotification] {
            let observer = NSWorkspace.shared.notificationCenter.addObserver(forName:event,object:nil,queue:.main) { [weak self] _ in
                MainActor.assumeIsolated { self?.observe(false) }
            }
            observers.append(observer)
        }
        // Event-driven updates handle Space/app/window changes immediately; keep a gentle 3s
        // fallback poll for passive window moves/resizes (cuts idle MainActor CPU ~3x).
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(3)) } catch { return }
                guard self != nil else { return }
                self?.refresh()
            }
        }
    }

    deinit {
        watcher?.cancel()
        debounceTask?.cancel()
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    /// Only report apps with some exposed area. Titles behind an overlapping
    /// window are not pixel evidence. A target always needs a fresh AX lookup.
    func layout() -> String {
        var seen = Set<String>()
        let visible = world.model.visibleWindows.compactMap { item -> String? in
            guard seen.insert(item.appName).inserted else { return nil }
            let side = displays.count > 1 ? item.displayPosition.map { " on \($0) display" } ?? "" : ""
            let partial = item.visibility == .partlyCovered ? " (partly covered)" : ""
            return item.appName + (item.pid == world.model.memory.frontPID ? " (foreground)" : "") + side + partial
        }
        return String(visible.prefix(10).joined(separator:", ").prefix(230))
    }
}
