import AppKit
import ApplicationServices

/// One authorized local panel, one app, one ephemeral tab strip. The controller
/// still checks foreground ownership before and after read(). Nothing here is
/// evidence for performing an action, answering another client or changing focus.
@MainActor
final class WindowObservationCache {
    typealias Observation = AgentPointer.TabObservation
    typealias Identity = AgentPointer.AXIdentity
    typealias Change = @MainActor @Sendable () -> Void

    struct Focus: Equatable {
        let identity: Identity
        // Nil when process lifetime or visual geometry cannot be established.
        let revision: Int?
        // AppKit compares NSRunningApplication instances by process identity.
        // The optional launch date is unavailable for some valid applications.
        var owner: NSRunningApplication?
    }

    protocol Monitor: AnyObject, Sendable {
        @MainActor func listen(_ changed: @escaping Change)
        @MainActor var valid: Bool { get }
    }

    struct Source {
        var authorized: () -> Bool = { AXIsProcessTrusted() }
        var now: () -> ContinuousClock.Instant = { .now }
        var monitor: (pid_t) -> Monitor? = { TabChangeMonitor(pid: $0) }
        var focus: (pid_t) throws -> Focus = { pid in
            let identity = try AgentPointer.focusedIdentity(pid: pid)
            guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated
            else { return Focus(identity: identity, revision: nil) }
            // A window move or title change can race a notification. Compare a
            // fresh visual stamp on each hit, keeping no second copy of titles.
            var stamp = Hasher()
            var count = 0
            for window in ScreenAndInput.listWindows() where window["pid"] as? Int == Int(pid) &&
                window["layer"] as? Int == 0 {
                guard let id = window["id"] as? Int, let bounds = window["bounds"] as? [String: Double]
                else { return Focus(identity: identity, revision: nil) }
                stamp.combine(id)
                stamp.combine(bounds)
                stamp.combine(window["title"] as? String)
                count += 1
            }
            return Focus(identity: identity, revision: count == 0 ? nil : stamp.finalize(), owner: app)
        }
        var scan: (pid_t, Bool) throws -> Observation = { pid, other in
            try other ? AgentPointer.observeOtherWindowTabs(pid: pid) : AgentPointer.observeTabs(pid: pid)
        }
    }

    private struct Request: Equatable {
        let pid: pid_t
        let expectedFocus: Identity?
        let otherWindow: Bool
        let requireFresh: Bool
        var canReuse: Bool { !otherWindow && !requireFresh }
    }

    private struct Entry {
        let focus: Focus
        let deadline: ContinuousClock.Instant
        let observation: Observation
    }

    private let source: Source
    private let lifetime: Duration = .milliseconds(350)
    private var pid: pid_t?
    private var epoch: UInt64 = 0
    private var monitor: Monitor?
    private var retryMonitorAfter: ContinuousClock.Instant?
    private var entry: Entry?
    private var expiry: Task<Void, Never>?
    private var request: Request?
    private var scan: Task<Void, Never>?
    private var readers: [UUID: CheckedContinuation<Observation, Error>] = [:]

    init(source: Source = Source()) { self.source = source }

    private static var changed: AgentPointer.Failure {
        .actionUnavailable("The window changed while reading tabs. Ask again.")
    }

    func invalidate() {
        epoch &+= 1
        pid = nil
        monitor = nil
        retryMonitorAfter = nil
        entry = nil
        expiry?.cancel()
        expiry = nil
        scan?.cancel()
        finish(.failure(Self.changed))
    }

    private func finish(_ result: Result<Observation, Error>) {
        let pending = readers
        readers.removeAll()
        request = nil
        scan = nil
        for reader in pending.values { reader.resume(with: result) }
    }

    /// Alternate-tab references and background-window reads always traverse live.
    func read(pid: pid_t, otherWindow: Bool, expectedFocus: Identity?,
              requireFresh: Bool) async throws -> Observation {
        try Task.checkCancellation()
        guard source.authorized() else { invalidate(); throw AgentPointer.Failure.accessibilityRequired }
        guard pid > 0, pid != getpid() else { invalidate(); throw AgentPointer.Failure.windowNotFound }
        let key = Request(pid: pid, expectedFocus: expectedFocus, otherWindow: otherWindow,
                          requireFresh: requireFresh)
        if self.pid != pid || monitor?.valid == false ||
            (request != nil && (!key.canReuse || request != key)) { invalidate() }
        if !key.canReuse { entry = nil }
        self.pid = pid
        guard readers.count < 16 else { throw AgentPointer.Failure.actionUnavailable("Tab inspection is busy.") }
        let version = epoch
        let reader = UUID()
        let value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                readers[reader] = continuation
                if scan == nil {
                    request = key
                    scan = Task {
                        do {
                            let snapshot = try await observe(key, version: version)
                            guard version == epoch else { return }
                            finish(.success(snapshot))
                        } catch {
                            guard version == epoch else { return }
                            finish(.failure(error))
                            invalidate()
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let waiter = self.readers.removeValue(forKey: reader) else { return }
                waiter.resume(throwing: CancellationError())
                if self.readers.isEmpty { self.invalidate() }
            }
        }
        try Task.checkCancellation()
        guard version == epoch, monitor?.valid != false else { throw Self.changed }
        guard source.authorized() else { invalidate(); throw AgentPointer.Failure.accessibilityRequired }
        return value
    }

    private func observe(_ key: Request, version: UInt64) async throws -> Observation {
        let source = source
        if monitor == nil, retryMonitorAfter.map({ source.now() >= $0 }) ?? true {
            let prepared = try await background { source.monitor(key.pid) }
            guard epoch == version else { throw Self.changed }
            monitor = prepared
            // Unsupported apps still get a fresh scan for every read. Avoid
            // paying repeated registration timeouts within the same burst.
            retryMonitorAfter = prepared == nil ? source.now() + .seconds(1) : nil
            prepared?.listen { [weak self] in
                guard let self, self.epoch == version else { return }
                self.invalidate()
            }
        }
        let before = try await background { try source.focus(key.pid) }
        guard epoch == version, monitor?.valid != false, source.authorized(),
              key.expectedFocus == nil || key.expectedFocus == before.identity else {
            throw Self.changed
        }
        if key.canReuse, monitor != nil, let entry, before == entry.focus, source.now() < entry.deadline {
            return entry.observation
        }
        entry = nil
        let deadline = source.now() + lifetime
        let value = try await background { try source.scan(key.pid, key.otherWindow) }
        guard epoch == version, value.focusedIdentity == before.identity,
              (value.identity != before.identity) == key.otherWindow,
              value.surface == nil || value.surface?.pid == key.pid else { throw Self.changed }
        let after = try await background { try source.focus(key.pid) }
        guard epoch == version, before == after, monitor?.valid != false,
              source.authorized() else { throw Self.changed }
        guard monitor != nil else { return value }
        if key.canReuse, after.revision != nil, !value.partial, !value.tabs.isEmpty,
           value.surface != nil, source.now() < deadline {
            entry = Entry(focus: after, deadline: deadline, observation: value)
        }
        // Hits never extend the lifetime. Release both data and app observation
        // during idle time, even if another read is never requested.
        expiry?.cancel()
        expiry = Task { [weak self] in
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled, self?.epoch == version else { return }
                self?.entry = nil
                try await Task.sleep(for: .seconds(3))
                if !Task.isCancelled, self?.epoch == version, self?.scan == nil { self?.invalidate() }
            } catch {}
        }
        return value
    }

    private func background<T: Sendable>(_ operation: @escaping () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try operation()
        }
        return try await withTaskCancellationHandler {
            let value = try await worker.value
            try Task.checkCancellation()
            return value
        } onCancel: { worker.cancel() }
    }
}

/// Register off the main thread. Only start receiving after installing the
/// invalidation handler on the main run loop. No unretained refcon is needed.
private final class TabChangeMonitor: WindowObservationCache.Monitor, @unchecked Sendable {
    private static let changed = Notification.Name("com.anemll.host.tab-observation-changed")
    private let observer: AXObserver
    private let app: NSRunningApplication
    private let pid: pid_t
    private var subscriptions: [(NotificationCenter, NSObjectProtocol)] = []

    @MainActor var valid: Bool { !app.isTerminated && app.processIdentifier == pid }

    init?(pid: pid_t) {
        guard let owner = NSRunningApplication(processIdentifier: pid), !owner.isTerminated else { return nil }
        var observer: AXObserver?
        let status = AXObserverCreate(pid, { observer, _, _, _ in
            NotificationCenter.default.post(name: TabChangeMonitor.changed, object: observer)
        }, &observer)
        guard status == .success, let observer else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.08)
        let events = [
            kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
            kAXFocusedUIElementChangedNotification, kAXWindowCreatedNotification,
            kAXWindowMovedNotification, kAXWindowResizedNotification,
            kAXUIElementDestroyedNotification, kAXLayoutChangedNotification,
            kAXValueChangedNotification, kAXTitleChangedNotification, kAXSelectedChildrenChangedNotification
        ]
        let started = ContinuousClock.now
        for event in events {
            guard !Task.isCancelled, started.duration(to: .now) < .milliseconds(50),
                  AXObserverAddNotification(observer, app, event as CFString, nil) == .success
            else { return nil } // Missing signals disable snapshot reuse.
        }
        self.observer = observer
        self.app = owner
        self.pid = pid
    }

    @MainActor func listen(_ invalidate: @escaping WindowObservationCache.Change) {
        let local = NotificationCenter.default
        subscriptions.append((local, local.addObserver(forName: Self.changed, object: observer, queue: .main) { _ in
            MainActor.assumeIsolated { invalidate() }
        }))
        let workspace = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.didDeactivateApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                      NSWorkspace.didLaunchApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification,
                      NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.screensDidSleepNotification] {
            subscriptions.append((workspace, workspace.addObserver(forName: event, object: nil, queue: .main) { [pid] note in
                if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                   app.processIdentifier != pid { return }
                MainActor.assumeIsolated { invalidate() }
            }))
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    deinit {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        for (center, subscription) in subscriptions { center.removeObserver(subscription) }
    }
}
