import Foundation
import CryptoKit

/// Reserve the desktop across suspension points, including the read back after a write.
/// Actor isolation alone permits other actions to start while the current one awaits.
actor ActionCoordinator {
    static let shared = ActionCoordinator()

    private var occupied = false
    private var waiters: [(id: UUID, ready: CheckedContinuation<Void, Error>)] = []

    var pendingCount: Int { waiters.count }

    func perform<Value>(_ action: () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        if occupied {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { ready in
                    waiters.append((id, ready))
                }
            } onCancel: {
                Task { await self.withdraw(id) }
            }
        } else {
            occupied = true
        }
        defer {
            // Hand off the reservation directly. A newly arriving caller cannot jump the queue.
            if waiters.isEmpty { occupied = false }
            else { waiters.removeFirst().ready.resume() }
        }
        try Task.checkCancellation()
        return try await action()
    }

    private func withdraw(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).ready.resume(throwing: CancellationError())
    }
}

enum ClientScope: String, CaseIterable, Sendable {
    case metadata, text, pixels, actions
}

/// Safe to display in the local menu. The credential is returned only once, on issue.
struct ClientGrant: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let scopes: Set<ClientScope>
}

enum ClientGrantError: LocalizedError {
    case stopped, invalidName, duplicateName, missingMetadata

    var errorDescription: String? {
        switch self {
        case .stopped: return "Start the host before adding a client."
        case .invalidName: return "Enter a single-line client name of up to 64 characters."
        case .duplicateName: return "This client name is in use. Revoke it first or choose a different name."
        case .missingMetadata: return "Include metadata access for this client."
        }
    }
}

/// A ticket captures the exact authorization in effect when a request entered the server.
/// Revocation never waits for the writer or for an Accessibility call.
final class ActionSession: @unchecked Sendable {
    struct Ticket: Sendable {
        fileprivate let generation: UUID
        fileprivate let clientID: UUID?
        fileprivate let systemGrant: UUID?
        let scopes: Set<ClientScope>
        fileprivate var debugID: UUID? = nil

        var isDebug: Bool { debugID != nil }
        var isOwner: Bool { clientID == nil && !isDebug }
        fileprivate var receiptOwner: UUID { clientID ?? generation }
    }

    enum Failure: Error {
        case expired, systemLocked, denied, invalidID, conflict, full
    }

    private let lock = NSLock()
    private var enabled = false
    private var token: String
    private var generation = UUID()
    private var systemGrant: UUID?
    private var clients: [UUID: (grant: ClientGrant, digest: SHA256.Digest)] = [:]
    private var viewer: (id: UUID, digest: SHA256.Digest, expiry: ContinuousClock.Instant)?
    private var receipts: [UUID: [UUID: Receipt]] = [:]

    init(token: String) { self.token = token }

    var clientGrants: [ClientGrant] {
        lock.withLock { clients.values.map(\.grant).sorted { $0.name < $1.name } }
    }

    func issueGrant(name: String, scopes: Set<ClientScope>) throws -> (grant: ClientGrant, token: String) {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.count <= 64,
              label.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
        else { throw ClientGrantError.invalidName }
        guard scopes.contains(.metadata) else { throw ClientGrantError.missingMetadata }
        let grant = ClientGrant(id: UUID(), name: label, scopes: scopes)
        // Keep the existing token shape so clients can reuse their masked credential entry.
        let secret = UUID().uuidString
        let digest = SHA256.hash(data: Data(secret.utf8))
        return try lock.withLock {
            guard enabled, !token.isEmpty else { throw ClientGrantError.stopped }
            guard !clients.values.contains(where: { $0.grant.name.caseInsensitiveCompare(label) == .orderedSame })
            else { throw ClientGrantError.duplicateName }
            clients[grant.id] = (grant, digest)
            return (grant, secret)
        }
    }

    func revokeGrant(id: UUID) {
        lock.withLock {
            if clients.removeValue(forKey: id) != nil { receipts[id] = nil }
        }
    }

    /// One disposable URL for the local viewer. Opening a new one retires
    /// the previous one without changing the owner's bearer credential.
    func issueViewerToken(now: ContinuousClock.Instant = .now) throws -> String {
        try lock.withLock {
            guard enabled, !token.isEmpty else { throw ClientGrantError.stopped }
            let secret = UUID().uuidString
            viewer = (UUID(), SHA256.hash(data: Data(secret.utf8)), now + .seconds(300))
            return secret
        }
    }

    func revokeViewer() { lock.withLock { viewer = nil } }

    // A query credential is accepted only for legacy routes selected by the caller.
    // A supplied Authorization header takes precedence even when it is invalid.
    func authorize(header: String?, query: String?, viewerRoute: Bool = false) -> Ticket? {
        lock.withLock {
            guard enabled, !token.isEmpty else { return nil }
            if (header ?? query) == token {
                return Ticket(generation: generation, clientID: nil, systemGrant: systemGrant,
                              scopes: Set(ClientScope.allCases))
            }
            if viewerRoute, let value = header ?? query, value.utf8.count == 36,
               let viewer, viewer.expiry > .now, viewer.digest == SHA256.hash(data: Data(value.utf8)) {
                return Ticket(generation: generation, clientID: nil, systemGrant: nil, scopes: [], debugID: viewer.id)
            }
            guard let header, header.utf8.count == 36 else { return nil }
            let digest = SHA256.hash(data: Data(header.utf8))
            guard let client = clients.values.first(where: { $0.digest == digest }) else { return nil }
            return Ticket(generation: generation, clientID: client.grant.id, systemGrant: nil,
                          scopes: client.grant.scopes)
        }
    }

    private func currentLocked(_ ticket: Ticket) -> Bool {
        guard enabled, generation == ticket.generation else { return false }
        if let id = ticket.debugID { return viewer.map { $0.id == id && $0.expiry > .now } ?? false }
        if let id = ticket.clientID { return clients[id] != nil }
        return true
    }

    func isCurrent(_ ticket: Ticket) -> Bool {
        lock.withLock { currentLocked(ticket) }
    }

    func canPost(_ ticket: Ticket) -> Bool {
        lock.withLock {
            ticket.isOwner && currentLocked(ticket) && systemGrant != nil && ticket.systemGrant == systemGrant
        }
    }

    func setSystemInputAllowed(_ allowed: Bool) {
        lock.withLock {
            if enabled && allowed { systemGrant = systemGrant ?? UUID() }
            else { systemGrant = nil }
        }
    }

    func setEnabled(_ value: Bool) {
        lock.withLock {
            enabled = value
            if !value {
                systemGrant = nil
                resetLocked()
            }
        }
    }

    func setToken(_ value: String) {
        lock.withLock {
            guard token != value else { return }
            token = value
            resetLocked()
        }
    }

    private func resetLocked() {
        generation = UUID()
        viewer = nil
        clients.removeAll()
        receipts.removeAll()
    }

    private struct Receipt {
        let fingerprint: SHA256.Digest
        let result: Result<[String: Any], Error>
    }

    private struct Reservation {
        let id: UUID
        let fingerprint: SHA256.Digest
        let previous: Receipt?
    }

    /// Called within the writer reservation. Retain only a digest of the arguments,
    /// including any dictated text. A retry after a failed read back must not write again.
    func dispatch(
        _ ticket: Ticket, operation: String, arguments: [String: Any],
        run: () throws -> [String: Any]
    ) throws -> [String: Any] {
        let reservation = try prepare(ticket, operation, arguments)
        let result = reservation?.previous?.result ?? Result { try run() }
        return try complete(ticket, reservation, result)
    }

    /// The caller holds the same writer reservation across the await. This is
    /// used for operations whose OS acknowledgment is delivered asynchronously.
    func dispatchAsync(
        _ ticket: Ticket, operation: String, arguments: [String: Any],
        run: () async throws -> [String: Any]
    ) async throws -> [String: Any] {
        let reservation = try prepare(ticket, operation, arguments)
        let result: Result<[String: Any], Error>
        if let previous = reservation?.previous {
            result = previous.result
        } else {
            do { result = .success(try await run()) }
            catch { result = .failure(error) }
        }
        return try complete(ticket, reservation, result)
    }

    private func prepare(_ ticket: Ticket, _ operation: String, _ arguments: [String: Any]) throws -> Reservation? {
        guard isCurrent(ticket) else { throw Failure.expired }
        guard ticket.scopes.contains(.actions) else { throw Failure.denied }
        if arguments["pointer"] as? String == "system", !canPost(ticket) { throw Failure.systemLocked }
        guard let raw = arguments["request_id"] else { return nil }
        guard let value = raw as? String, let id = UUID(uuidString: value) else { throw Failure.invalidID }
        var payload = arguments
        payload.removeValue(forKey: "request_id")
        let canonical = try JSONSerialization.data(withJSONObject: [operation, payload], options: [.sortedKeys])
        let digest = SHA256.hash(data: canonical)
        let previous = try lock.withLock { () throws -> Receipt? in
            guard currentLocked(ticket) else { throw Failure.expired }
            if let receipt = receipts[ticket.receiptOwner]?[id] {
                guard digest == receipt.fingerprint else { throw Failure.conflict }
                return receipt
            }
            // Never silently evict a live key. Stale retries could otherwise repeat a write.
            guard (receipts[ticket.receiptOwner]?.count ?? 0) < 1024 else { throw Failure.full }
            return nil
        }
        return Reservation(id: id, fingerprint: digest, previous: previous)
    }

    private func complete(_ ticket: Ticket, _ reservation: Reservation?,
                          _ result: Result<[String: Any], Error>) throws -> [String: Any] {
        try lock.withLock {
            guard currentLocked(ticket) else { throw Failure.expired }
            if let reservation, reservation.previous == nil {
                receipts[ticket.receiptOwner, default: [:]][reservation.id] =
                    Receipt(fingerprint: reservation.fingerprint, result: result)
            }
        }
        var response = try result.get()
        if let reservation {
            response["request_id"] = reservation.id.uuidString
            response["request_replay"] = reservation.previous != nil
        }
        return response
    }
}
