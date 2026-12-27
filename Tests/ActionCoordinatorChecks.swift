import Foundation

// No sockets, desktop events, model or Accessibility permission are required.
private actor Latch {
    private var ready = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !ready else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func signal() {
        ready = true
        waiter?.resume()
        waiter = nil
    }
}

private actor Desktop {
    private var active: Int?
    private var completed: Set<Int> = []

    func begin(_ id: Int) {
        precondition(active == nil, "A second action started before verification")
        active = id
    }

    func verify(_ id: Int) {
        precondition(active == id && completed.insert(id).inserted)
        active = nil
    }

    var count: Int { completed.count }
}

@main
struct ActionCoordinatorChecks {
    private enum Probe: Error { case lostReply }

    static func main() async throws {
        try await holdsThroughVerification()
        try await cancellationAndRevocation()
        try await repeatedRequests()
        try receiptLifetime()
        try receiptCapacity()
        try scopedGrants()
        try scopedReceipts()
        print("Action coordinator checks passed.")
    }

    private static func holdsThroughVerification() async throws {
        let writer = ActionCoordinator()
        let desktop = Desktop()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for id in 0..<300 {
                group.addTask {
                    try await writer.perform {
                        await desktop.begin(id)
                        await Task.yield()
                        await desktop.verify(id)
                    }
                }
            }
            try await group.waitForAll()
        }
        let count = await desktop.count
        precondition(count == 300)
    }

    private static func awaitQueue(_ writer: ActionCoordinator, _ size: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await writer.pendingCount != size {
            precondition(ContinuousClock.now < deadline, "Timed out waiting for the writer queue")
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private static func cancellationAndRevocation() async throws {
        let writer = ActionCoordinator(), session = ActionSession(token: "first")
        let entered = Latch(), release = Latch()
        session.setEnabled(true)
        session.setSystemInputAllowed(true)
        let ticket = session.authorize(header: "first", query: nil)!
        precondition(session.canPost(ticket))
        let first = Task {
            try await writer.perform {
                await entered.signal()
                await release.wait()
                try Task.checkCancellation()
            }
        }
        await entered.wait()
        let discarded = Task {
            try await writer.perform { () -> Void in
                preconditionFailure("Cancelled request ran")
            }
        }
        try await awaitQueue(writer, 1)
        let stale = Task {
            try await writer.perform {
                _ = try session.dispatch(ticket, operation: "move", arguments: [:]) {
                    preconditionFailure("Revoked credential reached dispatch")
                }
            }
        }
        try await awaitQueue(writer, 2)
        // Withdrawal must complete while the first operation is still suspended.
        discarded.cancel()
        try await awaitQueue(writer, 1)
        do { try await discarded.value; preconditionFailure() } catch is CancellationError {}

        first.cancel()
        session.setSystemInputAllowed(false)
        session.setSystemInputAllowed(true)
        precondition(!session.canPost(ticket), "Re-enabling input resurrected an old grant")
        do {
            _ = try session.dispatch(ticket, operation: "type", arguments: ["pointer": "system"]) {
                preconditionFailure("Old grant reached dispatch")
            }
            preconditionFailure()
        } catch ActionSession.Failure.systemLocked {}
        session.setToken("second")
        session.setToken("first")
        precondition(!session.isCurrent(ticket), "A token change resurrected an old ticket")
        try await awaitQueue(writer, 1)
        await release.signal()
        do { try await first.value; preconditionFailure() } catch is CancellationError {}
        do { try await stale.value; preconditionFailure() } catch ActionSession.Failure.expired {}
        let next = try await writer.perform { 17 }
        precondition(next == 17)
    }

    private static func repeatedRequests() async throws {
        let writer = ActionCoordinator(), session = ActionSession(token: "host")
        session.setEnabled(true)
        let ticket = session.authorize(header: "host", query: nil)!
        let id = UUID().uuidString
        let count = try await withThrowingTaskGroup(of: Int.self) { group in
            for i in 0..<32 {
                group.addTask {
                    try await writer.perform {
                        let args: [String: Any] = i.isMultiple(of: 2)
                            ? ["x": 10, "y": 20, "request_id": id]
                            : ["request_id": id.lowercased(), "y": 20, "x": 10]
                        let response = try session.dispatch(ticket, operation: "move", arguments: args) {
                            ["ok": true, "target": 17]
                        }
                        precondition(response["target"] as? Int == 17)
                        precondition(response["request_id"] as? String == id)
                        return response["request_replay"] as? Bool == false ? 1 : 0
                    }
                }
            }
            var dispatched = 0
            for try await increment in group { dispatched += increment }
            return dispatched
        }
        precondition(count == 1, "An identical input was dispatched twice")
        for (operation, x) in [("move", 11), ("click", 10)] {
            do {
                _ = try session.dispatch(ticket, operation: operation, arguments: ["request_id": id, "x": x, "y": 20]) {
                    preconditionFailure("Conflicting retry reached the desktop")
                }
                preconditionFailure()
            } catch ActionSession.Failure.conflict {}
        }
    }

    private static func receiptLifetime() throws {
        let session = ActionSession(token: "host")
        precondition(session.authorize(header: "host", query: nil) == nil)
        session.setEnabled(true)
        precondition(session.authorize(header: "invalid", query: nil) == nil)
        let ticket = session.authorize(header: nil, query: "host")!
        let args = ["request_id": UUID().uuidString]
        var writes = 0
        for _ in 0..<2 {
            do {
                _ = try session.dispatch(ticket, operation: "set_text_window", arguments: args) {
                    writes += 1
                    throw Probe.lostReply
                }
                preconditionFailure()
            } catch Probe.lostReply {}
        }
        precondition(writes == 1, "Lost acknowledgement caused a duplicate write")
        do {
            _ = try session.dispatch(ticket, operation: "move", arguments: ["request_id": "invalid"]) {
                preconditionFailure()
            }
            preconditionFailure()
        } catch ActionSession.Failure.invalidID {}
        session.setEnabled(false)
        session.setEnabled(true)
        precondition(!session.isCurrent(ticket))
        let fresh = session.authorize(header: "host", query: nil)!
        precondition(!session.canPost(fresh))
        for _ in 0..<2 {
            _ = try session.dispatch(fresh, operation: "move", arguments: [:]) {
                writes += 1
                return ["ok": true]
            }
        }
        precondition(writes == 3, "Unkeyed legacy actions must remain independent")
    }

    private static func receiptCapacity() throws {
        let session = ActionSession(token: "host")
        session.setEnabled(true)
        let ticket = session.authorize(header: "host", query: nil)!
        let first = UUID().uuidString
        for i in 0..<1024 {
            let key = i == 0 ? first : UUID().uuidString
            _ = try session.dispatch(ticket, operation: "move", arguments: ["request_id": key]) {
                ["ok": true]
            }
        }
        do {
            _ = try session.dispatch(ticket, operation: "move", arguments: ["request_id": UUID().uuidString]) {
                preconditionFailure("A full ledger accepted a new write")
            }
            preconditionFailure()
        } catch ActionSession.Failure.full {}
        let replay = try session.dispatch(ticket, operation: "move", arguments: ["request_id": first]) {
            preconditionFailure("The first receipt was evicted")
        }
        precondition(replay["request_replay"] as? Bool == true)
    }

    private static func scopedGrants() throws {
        let session = ActionSession(token: "host")
        do {
            _ = try session.issueGrant(name: "Reader", scopes: [.metadata])
            preconditionFailure()
        } catch ClientGrantError.stopped {}
        session.setEnabled(true)
        session.setSystemInputAllowed(true)
        for name in ["", "  ", "broken\nline", String(repeating: "a", count: 65)] {
            do {
                _ = try session.issueGrant(name: name, scopes: [.metadata])
                preconditionFailure()
            } catch ClientGrantError.invalidName {}
        }
        do {
            _ = try session.issueGrant(name: "No metadata", scopes: [.actions])
            preconditionFailure()
        } catch ClientGrantError.missingMetadata {}
        let reader = try session.issueGrant(name: " Reader ", scopes: [.metadata, .text])
        let writer = try session.issueGrant(name: "Writer", scopes: Set(ClientScope.allCases))
        precondition(reader.grant.name == "Reader")
        precondition(session.clientGrants == [reader.grant, writer.grant])
        precondition(reader.token != writer.token && reader.token != reader.grant.id.uuidString)
        do {
            _ = try session.issueGrant(name: "reader", scopes: [.metadata])
            preconditionFailure()
        } catch ClientGrantError.duplicateName {}
        precondition(session.authorize(header: nil, query: reader.token) == nil)
        precondition(session.authorize(header: reader.grant.id.uuidString, query: "host") == nil)
        let read = session.authorize(header: reader.token, query: "host")!
        let write = session.authorize(header: writer.token, query: nil)!
        let owner = session.authorize(header: "host", query: nil)!
        precondition(read.scopes == [.metadata, .text] && !read.isOwner)
        precondition(!session.canPost(read) && !session.canPost(write) && session.canPost(owner))
        do {
            _ = try session.dispatch(read, operation: "focus", arguments: [:]) { preconditionFailure() }
            preconditionFailure()
        } catch ActionSession.Failure.denied {}
        do {
            _ = try session.dispatch(write, operation: "focus", arguments: ["pointer": "system"]) {
                preconditionFailure()
            }
            preconditionFailure()
        } catch ActionSession.Failure.systemLocked {}
        session.revokeGrant(id: reader.grant.id)
        precondition(session.authorize(header: reader.token, query: nil) == nil && !session.isCurrent(read))
        precondition(session.isCurrent(write) && session.isCurrent(owner))
        let replacement = try session.issueGrant(name: "Reader", scopes: [.metadata])
        precondition(replacement.token != reader.token && !session.isCurrent(read))
        session.setToken("new")
        precondition(session.clientGrants.isEmpty && !session.isCurrent(write) && !session.isCurrent(owner))
        precondition(session.authorize(header: replacement.token, query: nil) == nil)
        let restarted = try session.issueGrant(name: "Restart", scopes: [.metadata])
        session.setEnabled(false)
        session.setEnabled(true)
        precondition(session.clientGrants.isEmpty && session.authorize(header: restarted.token, query: nil) == nil)
    }

    private static func scopedReceipts() throws {
        let session = ActionSession(token: "host")
        session.setEnabled(true)
        let args = ["request_id": UUID().uuidString]
        let first = try session.issueGrant(name: "One", scopes: [.metadata, .actions])
        let second = try session.issueGrant(name: "Two", scopes: [.metadata, .actions])
        for round in 0..<2 {
            for (index, token) in ["host", first.token, second.token].enumerated() {
                let ticket = session.authorize(header: token, query: nil)!
                let response = try session.dispatch(ticket, operation: "focus", arguments: args) {
                    precondition(round == 0)
                    return ["index": index]
                }
                precondition(response["index"] as? Int == index, "Replay leaked between clients")
                precondition(response["request_replay"] as? Bool == (round == 1))
            }
        }
        for (client, keyed) in [(first, false), (second, true)] {
            let ticket = session.authorize(header: client.token, query: nil)!
            let payload = keyed ? ["request_id": UUID().uuidString] : [:]
            do {
                _ = try session.dispatch(ticket, operation: "focus", arguments: payload) {
                    session.revokeGrant(id: client.grant.id)
                    return ["private": true]
                }
                preconditionFailure("A revoked client received a response")
            } catch ActionSession.Failure.expired {}
        }
    }
}
