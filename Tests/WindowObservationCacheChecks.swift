import ApplicationServices
import Foundation

// The fixture creates local AX identity handles for impossible PIDs. It never
// queries a process, probes permissions, attaches a real observer or posts input.
private typealias Cache = WindowObservationCache
private typealias Identity = AgentPointer.AXIdentity

private final class Monitor: Cache.Monitor {
    @MainActor var valid = true
    @MainActor var change: Cache.Change?
    @MainActor func listen(_ changed: @escaping Cache.Change) { change = changed }
}

private final class Fixture: @unchecked Sendable {
    static let pid: pid_t = .max - 101
    static let first = Identity(AXUIElementCreateApplication(pid))
    static let second = Identity(AXUIElementCreateApplication(pid - 1))

    struct State {
        var authorized = true
        var monitoring = true
        var monitor: Monitor?
        var focus = first
        var revision: Int? = 1
        var partial = false
        var empty = false
        var surface = true
        var gate: DispatchSemaphore?
        var scans = 0
        var registrations = 0
        var probes = 0
        var grants = 0
        var delay = 0
        // Use deterministic deadlines unless testing the real monotonic clock.
        var time: ContinuousClock.Instant? = .now + .seconds(30)
    }

    private let lock = NSLock()
    private var state = State()

    func update(_ block: (inout State) -> Void) {
        lock.withLock { block(&state) }
    }
    var snapshot: State { lock.withLock { state } }

    @MainActor func cache() -> Cache {
        let source = Cache.Source(
            authorized: { self.update { $0.grants += 1 }; return self.snapshot.authorized },
            now: { self.snapshot.time ?? .now },
            monitor: { _ in
                let monitor = Monitor()
                self.update {
                    $0.registrations += 1
                    $0.monitor = $0.monitoring ? monitor : nil
                }
                return self.snapshot.monitor
            },
            focus: { _ in
                self.update { $0.probes += 1 }
                let state = self.snapshot
                return .init(identity: state.focus, revision: state.revision)
            },
            scan: { pid, other in
                let s = self.lock.withLock { () -> State in
                    self.state.scans += 1
                    defer { self.state.gate = nil }
                    return self.state
                }
                if let gate = s.gate {
                    precondition(gate.wait(timeout: .now() + 5) == .success, "Scan fixture timed out")
                }
                if s.delay > 0 { Thread.sleep(forTimeInterval: Double(s.delay) / 1000) }
                let tab = AgentPointer.VisibleTab(title: "Read \(s.scans)", selected: true, position: nil,
                                                  identity: Self.first, identifier: nil)
                return .init(focusedIdentity: s.focus, identity: other ? Self.second : s.focus,
                             surface: s.surface ? .init(id: 77, pid: pid) : nil,
                             tabs: s.empty ? [] : [tab], partial: s.partial)
            })
        return Cache(source: source)
    }
}

@main @MainActor
private struct WindowObservationCacheChecks {
    static func main() async throws {
        try await reuseAndRefresh()
        try await readThroughCases()
        try await invalidation()
        try await races()
        try await cancellation()
        try await timing()
        print("Window observation cache checks passed.")
    }

    @discardableResult
    static func read(_ cache: Cache, other: Bool = false, fresh: Bool = false,
                     pid: pid_t = Fixture.pid, expected: Identity? = nil) async throws -> String {
        let value = try await cache.read(pid: pid, otherWindow: other, expectedFocus: expected, requireFresh: fresh)
        return value.tabs.first?.title ?? ""
    }

    static func wait(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() {
            precondition(ContinuousClock.now < deadline, "Expected operation did not start")
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    static func rejected(_ action: () async throws -> String) async throws {
        do {
            _ = try await action()
            preconditionFailure("Invalidated request returned an observation")
        } catch AgentPointer.Failure.actionUnavailable {}
        catch AgentPointer.Failure.accessibilityRequired {}
    }

    static func reuseAndRefresh() async throws {
        let f = Fixture(), cache = f.cache()
        defer { cache.invalidate() }
        let original = try await read(cache, expected: Fixture.first)
        f.update { $0.time! += .milliseconds(349) }
        let repeated = try await read(cache)
        precondition(original == repeated && f.snapshot.scans == 1 && f.snapshot.probes == 3)
        f.update { $0.time! += .milliseconds(1) }
        let expired = try await read(cache)
        precondition(expired != repeated && f.snapshot.scans == 2, "A hit extended the original deadline")
        f.update { $0.revision = 2 }
        try await read(cache)
        precondition(f.snapshot.scans == 3, "Missed a geometry change without a notification")
        f.update { $0.focus = Fixture.second }
        try await rejected { try await read(cache, expected: Fixture.first) }
        precondition(f.snapshot.scans == 3, "Scanned a different window than requested")
        try await read(cache)
        precondition(f.snapshot.scans == 4)
        f.update { $0.focus = Fixture.first }
        try await read(cache)
        try await read(cache, fresh: true)
        try await read(cache, fresh: true)
        try await read(cache, other: true)
        try await read(cache, other: true)
        precondition(f.snapshot.scans == 9, "Background or follow-up query reused a snapshot")
    }

    static func readThroughCases() async throws {
        let changes: [(inout Fixture.State) -> Void] = [
            { $0.monitoring = false }, { $0.partial = true }, { $0.empty = true },
            { $0.revision = nil }, { $0.surface = false }
        ]
        for change in changes {
            let f = Fixture(), cache = f.cache()
            f.update(change)
            try await read(cache)
            try await read(cache)
            precondition(f.snapshot.scans == 2)
            cache.invalidate()
        }
        let f = Fixture(), cache = f.cache()
        defer { cache.invalidate() }
        f.update { $0.monitoring = false }
        try await read(cache)
        f.update { $0.monitoring = true; $0.time! += .milliseconds(999) }
        try await read(cache)
        precondition(f.snapshot.scans == 2 && f.snapshot.registrations == 1,
                     "Unsupported app either cached a result or retried too soon")
        f.update { $0.time! += .milliseconds(1) }
        try await read(cache)
        try await read(cache)
        precondition(f.snapshot.scans == 3 && f.snapshot.registrations == 2,
                     "Failed to recover after a transient observer registration failure")
    }

    static func invalidation() async throws {
        let f = Fixture(), cache = f.cache()
        defer { cache.invalidate() }
        try await read(cache)
        let old = f.snapshot.monitor!
        old.change!()
        try await read(cache)
        precondition(f.snapshot.scans == 2)
        old.change!()
        try await read(cache)
        precondition(f.snapshot.scans == 2, "An old observer invalidated a new generation")
        f.snapshot.monitor!.valid = false
        try await read(cache)
        precondition(f.snapshot.scans == 3, "Reused observation after process termination")
        try await read(cache, pid: Fixture.pid - 2)
        precondition(f.snapshot.scans == 4, "Reused observation across app instances")
        f.update { $0.authorized = false }
        try await rejected { try await read(cache) }
        f.update { $0.authorized = true }
        try await read(cache)
        precondition(f.snapshot.scans == 5)
        cache.invalidate()
        try await read(cache)
        precondition(f.snapshot.scans == 6, "Context clear left a snapshot behind")
    }

    static func races() async throws {
        let f = Fixture(), cache = f.cache()
        defer { cache.invalidate() }
        let gate = DispatchSemaphore(value: 0)
        f.update { $0.gate = gate }
        let old = Task { try await read(cache) }
        try await wait { f.snapshot.scans == 1 }
        f.snapshot.monitor!.change!()
        try await rejected { try await old.value }
        let fresh = try await read(cache)
        gate.signal()
        try await Task.sleep(for: .milliseconds(10))
        let repeated = try await read(cache)
        precondition(fresh == "Read 2" && repeated == fresh, "Late completion replaced a newer observation")

        for change in 0..<4 {
            let gate = DispatchSemaphore(value: 0)
            f.update { $0.gate = gate }
            let inProgress = Task { try await read(cache, fresh: true) }
            try await wait { f.snapshot.gate == nil }
            switch change {
            case 0: f.update { $0.revision = 10 }
            case 1: f.update { $0.focus = Fixture.second }
            case 2: f.snapshot.monitor!.valid = false
            default: f.update { $0.authorized = false }
            }
            gate.signal()
            try await rejected { try await inProgress.value }
        }
    }

    static func cancellation() async throws {
        let f = Fixture(), cache = f.cache()
        defer { cache.invalidate() }
        let gate = DispatchSemaphore(value: 0)
        f.update { $0.gate = gate }
        let first = Task { try await read(cache) }
        try await wait { f.snapshot.scans == 1 }
        let count = f.snapshot.grants
        let second = Task { try await read(cache) }
        try await wait { f.snapshot.grants > count }
        first.cancel()
        do { _ = try await first.value; preconditionFailure() } catch is CancellationError {}
        gate.signal()
        let title = try await second.value
        precondition(title == "Read 1" && f.snapshot.scans == 1, "Cancelled a coalesced peer")
        let finalGate = DispatchSemaphore(value: 0)
        f.update { $0.gate = finalGate }
        let last = Task { try await read(cache, fresh: true) }
        try await wait { f.snapshot.scans == 2 }
        last.cancel()
        do { _ = try await last.value; preconditionFailure() } catch is CancellationError {}
        finalGate.signal()
        let afterCancel = try await read(cache)
        precondition(afterCancel == "Read 3", "Last reader cancellation retained a cancelled scan")
    }

    static func timing() async throws {
        for monitoring in [false, true] {
            let f = Fixture(), cache = f.cache()
            f.update { $0.monitoring = monitoring; $0.delay = 5; $0.time = nil }
            let start = ContinuousClock.now
            for _ in 0..<20 { try await read(cache) }
            let elapsed = start.duration(to: .now)
            print("Synthetic 20 reads, 5 ms traversal, observer \(monitoring): \(f.snapshot.scans) scans, \(elapsed)")
            precondition(monitoring ? f.snapshot.scans < 20 : f.snapshot.scans == 20)
            cache.invalidate()
        }
    }
}
