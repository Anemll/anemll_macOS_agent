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
    private var observers = [NSObjectProtocol]()
    var onReset: (() -> Void)?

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
            for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
            observers.removeAll()
            world.stopObserving()
            world.invalidate()
            signature = nil
            revision &+= 1
            onReset?()
            return
        }
        guard watcher == nil else { return }
        world.startObserving()
        refresh()
        for event in [NSWorkspace.didLaunchApplicationNotification,NSWorkspace.sessionDidResignActiveNotification,NSWorkspace.screensDidSleepNotification] {
            let observer = NSWorkspace.shared.notificationCenter.addObserver(forName:event,object:nil,queue:.main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if event == NSWorkspace.didLaunchApplicationNotification { self?.refresh() }
                    else { self?.observe(false) }
                }
            }
            observers.append(observer)
        }
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(1)) } catch { return }
                guard self != nil else { return }
                self?.refresh()
            }
        }
    }

    deinit {
        watcher?.cancel()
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
