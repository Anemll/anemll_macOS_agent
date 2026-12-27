import AppKit
import ApplicationServices

private typealias Cache = WindowObservationCache

/// Publish a fixture-local AX focus without giving the helper application
/// keyboard focus. No activation, make-key, or system input is necessary.
private final class FixtureApplication: NSApplication {
    var fixtureFocus: NSWindow? {
        didSet { NSAccessibility.post(element: self, notification: .focusedWindowChanged) }
    }
    override func accessibilityFocusedWindow() -> Any? { fixtureFocus }
}

/// Count real scans and real AX invalidations without replacing either source.
private final class Meter: @unchecked Sendable {
    struct Counts {
        var scans = 0
        var attempts = 0
        var registrations = 0
        var changes = 0
        var listening = false
    }
    private let lock = NSLock()
    private var state = Counts()
    var counts: Counts { lock.withLock { state } }

    private final class Listener: Cache.Monitor {
        let observer: Cache.Monitor
        let meter: Meter
        init(_ observer: Cache.Monitor, _ meter: Meter) {
            self.observer = observer
            self.meter = meter
        }
        @MainActor var valid: Bool { observer.valid }
        @MainActor func listen(_ changed: @escaping Cache.Change) {
            observer.listen { [meter] in
                meter.lock.withLock {
                    meter.state.changes += 1
                    meter.state.listening = false
                }
                changed()
            }
        }
    }

    @MainActor func makeCache() -> Cache {
        var source = Cache.Source()
        let scan = source.scan, register = source.monitor
        source.scan = { [self] pid, other in
            lock.withLock { state.scans += 1 }
            return try scan(pid, other)
        }
        source.monitor = { [self] pid in
            lock.withLock { state.attempts += 1; state.listening = false }
            guard let monitor = register(pid) else { return nil }
            lock.withLock { state.registrations += 1; state.listening = true }
            return Listener(monitor, self)
        }
        return Cache(source: source)
    }
}

/// Only the child process publishes windows. All AX queries are scoped to its PID.
@main @MainActor
struct TabWindowChecks {
    struct Failure: Error, CustomStringConvertible {
        var description: String
        init(_ reason: String) { description = reason }
    }

    private final class Decisions: NSObject, NSTabViewDelegate {
        var count = 0
        var allowed = true
        func tabView(_ tabView: NSTabView, shouldSelect tabViewItem: NSTabViewItem?) -> Bool {
            // Independent of the parent's AX observer. The app itself knows
            // which of the two identically labelled tab strips was touched.
            guard tabView.window === (NSApp as? FixtureApplication)?.fixtureFocus else { exit(8) }
            count += 1
            return allowed
        }
    }
    private static let decisions = Decisions()

    private final class DisabledTab: NSTabViewItem {
        @objc func isAccessibilityEnabled() -> Bool { false }
    }

    /// The only source of UI changes is this fixture's own view hierarchy.
    /// Acknowledgements synchronize tests even when AX notifications are unavailable.
    static func change(_ command: String, windows: [NSWindow]) {
        switch command {
        case "separate":
            windows[0].setFrameOrigin(NSPoint(x: 530, y: 134))
        case "select", "reorder":
            for window in windows {
                let tabs = window.contentView!.subviews.compactMap { $0 as? NSButton }
                if command == "select" {
                    tabs[0].state = .off
                    tabs[1].state = .on
                    NSAccessibility.post(element: tabs[1], notification: .valueChanged)
                } else {
                    let first = tabs[0].frame
                    tabs[0].frame = tabs[1].frame
                    tabs[1].frame = first
                    NSAccessibility.post(element: window, notification: .layoutChanged)
                }
            }
        case "focusBlue": (NSApp as? FixtureApplication)?.fixtureFocus = windows[0]
        case "focusGreen": (NSApp as? FixtureApplication)?.fixtureFocus = windows[1]
        case "session":
            windows[0].orderOut(nil)
            let window = windows[1]
            window.setContentSize(NSSize(width:1080,height:126))
            window.center()
            window.orderFrontRegardless()
            let strip = NSTabView(frame:window.contentView!.bounds)
            for name in ["Running Qwen4-35B server mode","Terp / X","Forge Research · ANEMLL","(4) Home / X","Ivan on X","Home / X"] {
                let tab = NSTabViewItem(identifier:name)
                tab.label = name
                strip.addTabViewItem(tab)
            }
            strip.selectTabViewItem(at:5)
            window.contentView = strip
            strip.delegate = decisions
        case "native", "web", "duplicate", "disabled", "many", "history", "scene":
            for window in windows {
                let strip = NSTabView(frame: window.contentView!.bounds)
                let names = command == "scene" ? ["Anemll/anemll-forge","Local AI on X","Forge Research · ANEMLL","Home / X","Apple MLX on X"] :
                    command == "history" ? ["Overview","Qwen4-35B","Research"] :
                    command == "many" ? ["Overview", "Research", "Forge Research"] : ["Overview", "Research"]
                for name in names {
                    let item = command == "disabled" && name == "Research"
                        ? DisabledTab(identifier: name) : NSTabViewItem(identifier: name)
                    item.label = command == "duplicate" ? "Overview" : name
                    strip.addTabViewItem(item)
                }
                if command == "web" {
                    let wrapper = NSView(frame: strip.frame)
                    wrapper.setAccessibilityElement(true)
                    wrapper.setAccessibilityRole(.init(rawValue: "AXWebArea"))
                    wrapper.addSubview(strip)
                    window.contentView = wrapper
                } else {
                    window.contentView = strip
                }
                strip.delegate = decisions
            }
        case "rename":
            for window in windows {
                (window.contentView as? NSTabView)?.tabViewItem(at: 1).label = "Changed"
            }
        case "retitle":
            for window in windows { window.title = "New fixture title" }
        case "navigate":
            for window in windows { window.title = "Another document" }
        case "deny": decisions.allowed = false
        case "allow": decisions.allowed = true
        case "resetCount": decisions.count = 0
        case "attempts0", "attempts1", "attempts2":
            guard command == "attempts\(decisions.count)" else { exit(3) }
        default: exit(2)
        }
        FileHandle.standardOutput.write(Data([1]))
    }

    static func main() {
        guard let app = FixtureApplication.shared as? FixtureApplication else { exit(5) }
        app.setActivationPolicy(.accessory)
        if CommandLine.arguments.last == "--fixture" {
            app.finishLaunching()
            let rect = NSRect(x: 130, y: 134, width: 380, height: 112)
            let windows = ["Blue", "Green"].map { color -> NSWindow in
                let window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .miniaturizable],
                                      backing: .buffered, defer: false)
                window.title = "CC window test"
                window.animationBehavior = .none
                window.tabbingMode = .disallowed
                window.ignoresMouseEvents = true
                for (index, name) in ["Overview", "Research"].enumerated() {
                    let button = NSButton(radioButtonWithTitle: "\(color) \(name)", target: nil, action: nil)
                    button.frame = NSRect(x: 14 + 180 * index, y: 48, width: 172, height: 26)
                    button.state = index == 0 ? .on : .off
                    button.setAccessibilitySubrole(.init(rawValue: "AXTabButton"))
                    button.setAccessibilityIdentifier("\(color)-\(index)")
                    window.contentView?.addSubview(button)
                }
                window.orderFrontRegardless()
                return window
            }
            app.fixtureFocus = windows.last
            DispatchQueue.global().async {
                while let command = readLine() {
                    DispatchQueue.main.async { change(command, windows: windows) }
                }
                DispatchQueue.main.async { exit(0) }
            }
            // If the parent is stopped while debugging, the fixture exits on its own.
            let lifetime = ProcessInfo.processInfo.environment["CC_TAB_SOAK"] == "1" ? 90 : 12
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(lifetime)) { exit(0) }
            withExtendedLifetime(windows) { RunLoop.main.run() }
            return
        }
        Task {
            do {
                try await run()
                print("Window ownership, suppressed overlays and cache checks passed.")
                exit(0)
            } catch {
                print("Tab window checks failed:", error)
                exit(1)
            }
        }
        RunLoop.main.run()
    }

    static func run() async throws {
        guard AXIsProcessTrusted() else { throw Failure("Accessibility access is required for this opt-in test.") }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--fixture"]
        if CommandLine.arguments.contains("--soak") || CommandLine.arguments.contains("--worker") {
            child.environment = ProcessInfo.processInfo.environment.merging(["CC_TAB_SOAK":"1"]) { _, new in new }
        }
        let commands = Pipe(), replies = Pipe()
        child.standardInput = commands
        child.standardOutput = replies
        let before = NSWorkspace.shared.frontmostApplication?.processIdentifier
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let pid = child.processIdentifier
        for _ in 0..<60 {
            if ScreenAndInput.listWindows().filter({ $0["pid"] as? Int == Int(pid) && $0["layer"] as? Int == 0 }).count == 2 {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(180))
        guard before == NSWorkspace.shared.frontmostApplication?.processIdentifier,
              before != pid, before != getpid() else { throw Failure("Unexpected foreground change at startup") }
        let mouse = ScreenAndInput.mouseLocation()
        let first = try AgentPointer.observeTabs(pid: pid)
        let second = try AgentPointer.observeOtherWindowTabs(pid: pid)
        let again = try AgentPointer.observeTabs(pid: pid)
        guard first.identity == second.focusedIdentity, first.identity != second.identity,
              first.identity == again.identity else { throw Failure("Incorrect focus or owner") }
        for snapshot in [first, second, again] {
            guard !snapshot.partial, snapshot.tabs.count == 2, snapshot.tabs.first?.selected == true else {
                throw Failure("Incomplete fixture tab set \(snapshot.tabs.map(\.title))")
            }
            guard snapshot.surface == nil, snapshot.tabs.allSatisfy({ $0.position == nil }) else {
                throw Failure("Ambiguous surface was used for an overlay")
            }
        }
        guard Set([first.tabs[0].title, second.tabs[0].title]) == ["Blue Overview", "Green Overview"],
              first.tabs.map(\.identity) == again.tabs.map(\.identity) else { throw Failure("Tab identity drift") }
        guard before == NSWorkspace.shared.frontmostApplication?.processIdentifier,
              mouse == ScreenAndInput.mouseLocation() else { throw Failure("Focus or pointer moved during the scan") }
        func send(_ command: String) async throws {
            try commands.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8))
            for try await byte in replies.fileHandleForReading.bytes where byte == 1 { return }
            throw Failure("The fixture did not acknowledge \(command)")
        }
        #if CC_SESSION_REPLAY
        try await send("session")
        try await replaySession(child)
        #else
        try await checkCache(pid: pid, original: first, other: second, change: send)
        try await checkSelection(child, change: send)
        try await checkPanelSelection(child, change: send)
        #endif
        guard before == NSWorkspace.shared.frontmostApplication?.processIdentifier
        else { throw Failure("An accessory affected the foreground app") }
    }

    static func checkSelection(_ child: Process, change: (String) async throws -> Void) async throws {
        let pid = child.processIdentifier
        func read() throws -> AgentPointer.TabObservation { try AgentPointer.observeTabs(pid: pid) }
        func requireBlocked(_ snapshot: AgentPointer.TabObservation) throws {
            do {
                _ = try AgentPointer.selectFixtureTab(in: child, expected: snapshot, index: 1) { false }
                throw Failure("Invalid selection was accepted")
            } catch AgentPointer.Failure.actionUnavailable {}
        }
        // The synthetic radio buttons from the cache test have the right subrole
        // yet no tab-group parent. Even exact title matches cannot become actions.
        guard try !read().canSelectNativeTab(at: 1) else { throw Failure("Ungrouped controls accepted") }
        for kind in ["web", "duplicate", "disabled"] {
            try await change(kind)
            let snapshot = try read()
            guard !snapshot.canSelectNativeTab(at: 1) else { throw Failure("Accepted \(kind)") }
            try requireBlocked(snapshot)
        }
        try await change("native")
        let original = try read()
        guard original.canSelectNativeTab(at: 1), !original.canSelectNativeTab(at: 0),
              !original.canSelectNativeTab(at: 2), !original.canSelectNativeTab(at: -1),
              original.tabs.map(\.title) == ["Overview","Research"] else {
            throw Failure("NSTabView group was not recognized")
        }
        do {
            _ = try AgentPointer.selectNativeTab(pid: pid, expected: original, index: 1) { false }
            throw Failure("Production guard permitted an inactive window")
        } catch AgentPointer.Failure.actionUnavailable {}
        try requireBlocked(AgentPointer.observeOtherWindowTabs(pid: pid))
        try await change("retitle")
        try requireBlocked(original)
        let retitled = try read()
        try await change("rename")
        try requireBlocked(retitled)
        let fresh = try read()
        do {
            _ = try AgentPointer.selectFixtureTab(in: child, expected: fresh, index: 1) { false }
            throw Failure("Final dispatch gate ignored")
        } catch AgentPointer.Failure.stopped {}
        do {
            _ = try await Task {
                try AgentPointer.selectFixtureTab(in: child, expected: fresh, index: 1) {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return true
                }
            }.value
            throw Failure("Cancellation at the final gate was ignored")
        } catch is CancellationError {}
        try await change("attempts0")
        try await change("deny")
        do {
            _ = try AgentPointer.selectFixtureTab(in: child, expected: fresh, index: 1) { true }
            throw Failure("Unverified press was reported successful")
        } catch AgentPointer.Failure.actionUnavailable {}
        try await change("attempts1")
        try await change("allow")
        let after = try AgentPointer.selectFixtureTab(in: child, expected: fresh, index: 1) { true }
        guard after.tabs.map(\.selected) == [false,true],
              after.tabs.map(\.identity) == fresh.tabs.map(\.identity) else {
            throw Failure("Native selected state did not change")
        }
        try requireBlocked(fresh)
        try await change("attempts2")
        print("One denied, one confirmed native selection in fixture, no dispatch on stale or inactive targets")
    }

    static func checkCache(pid: pid_t, original: AgentPointer.TabObservation, other: AgentPointer.TabObservation,
                           change: (String) async throws -> Void) async throws {
        try await change("separate")
        try await Task.sleep(for: .milliseconds(80))
        let meter = Meter(), cache = meter.makeCache()
        defer { cache.invalidate() }
        func read(fresh: Bool = false) async throws -> AgentPointer.TabObservation {
            try await cache.read(pid: pid, otherWindow: false, expectedFocus: original.identity, requireFresh: fresh)
        }
        func measure(_ label: String, count: Int, direct: Bool = false,
                     _ run: () async throws -> AgentPointer.TabObservation) async throws {
            let before = meter.counts
            var times: [Double] = []
            for _ in 0..<count {
                let start = ContinuousClock.now
                let result = try await run()
                let duration = start.duration(to: .now).components
                times.append(Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15)
                guard result.surface?.pid == pid, !result.partial, result.identity == original.identity,
                      result.tabs.map(\.identity) == original.tabs.map(\.identity),
                      result.tabs.map(\.selected) == [true, false] else {
                    throw Failure("Incorrect result for \(label)")
                }
            }
            let after = meter.counts
            let median = String(format: "%.2f", times.sorted()[times.count / 2])
            let scans = direct ? count : after.scans - before.scans
            print("\(label): \(count) reads, median \(median) ms, \(scans) scans, " +
                  "\(after.registrations - before.registrations)/\(after.attempts - before.attempts) observers")
        }
        let direct = Cache.Source().scan
        try await measure("Direct AX", count: 15, direct: true) {
            try await Task.detached { try direct(pid, false) }.value
        }
        try await measure("Require fresh", count: 15) { try await read(fresh: true) }
        guard meter.counts.scans == 15 else { throw Failure("A fresh read hit cache") }
        var lastCold = ContinuousClock.now
        try await measure("Cold cache", count: 5) {
            cache.invalidate()
            lastCold = .now
            return try await read()
        }
        let initial = meter.counts
        try await measure("Warm cache", count: 15) { try await read() }
        let warm = meter.counts
        if !initial.listening && warm.registrations == initial.registrations && warm.scans != initial.scans + 15 {
            throw Failure("Cached a read without a complete observer")
        }
        if initial.listening && initial.changes == warm.changes && lastCold.duration(to: .now) < .milliseconds(350)
            && warm.scans != initial.scans { throw Failure("Rescanned unchanged windows with an observer") }
        for command in ["select", "reorder"] {
            let before = meter.counts
            try await change(command)
            let deadline = ContinuousClock.now + .milliseconds(150)
            while meter.counts.changes == before.changes && before.listening && .now < deadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            if before.listening && meter.counts.changes == before.changes {
                throw Failure("Missed AX notification for \(command)")
            }
            // A pair of notifications may still be draining on the run loop.
            try await Task.sleep(for: .milliseconds(10))
            let changed = try await read()
            let reversed = command == "reorder"
            let identities = original.tabs.map(\.identity)
            guard meter.counts.scans == before.scans + 1,
                  changed.tabs.map(\.identity) == (reversed ? Array(identities.reversed()) : identities),
                  changed.tabs.map(\.selected) == [reversed, !reversed] else {
                throw Failure("Returned stale tabs after \(command)")
            }
            print("\(command): \(meter.counts.changes - before.changes) invalidations, fresh scan")
        }
        try await change(original.tabs[0].title.hasPrefix("Blue") ? "focusGreen" : "focusBlue")
        try await Task.sleep(for: .milliseconds(50))
        if try AgentPointer.focusedIdentity(pid: pid) == other.identity {
            do {
                _ = try await read()
                throw Failure("Served the previous window after focus changed")
            } catch AgentPointer.Failure.actionUnavailable {}
            let current = try await cache.read(pid: pid, otherWindow: false, expectedFocus: other.identity,
                                               requireFresh: false)
            guard current.identity == other.identity else { throw Failure("Stale focus identity") }
            print("Changed fixture focus rejected old identity and returned new owner")
        } else {
            print("Accessory did not grant key window change, skipping real focus test")
        }
    }
}
