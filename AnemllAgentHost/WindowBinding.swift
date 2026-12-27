import ApplicationServices
import Foundation

extension AgentPointer {
    /// Session-local equality only. Do not expose an AX handle to a client or treat
    /// a previous observation as authority to act on a UI element.
    /// The reference is immutable and only compared with CFEqual across tasks.
    struct AXIdentity: Equatable, @unchecked Sendable {
        private let element: AXUIElement

        init(_ element: AXUIElement) { self.element = element }

        static func == (left: Self, right: Self) -> Bool {
            CFEqual(left.element, right.element)
        }
    }
}

/// Public Accessibility and Window Server snapshots do not share a guaranteed ID.
/// Resolve the semantic target first. Optional visual feedback has its own checks.
enum WindowBinding {
    struct Frame {
        let bounds: CGRect
        let title: String?

        func matches(_ other: CGRect, tolerance: CGFloat = 1) -> Bool {
            abs(bounds.minX - other.minX) <= tolerance &&
            abs(bounds.minY - other.minY) <= tolerance &&
            abs(bounds.width - other.width) <= tolerance &&
            abs(bounds.height - other.height) <= tolerance
        }
    }

    struct Surface {
        let key: AgentPointer.WindowKey
        let frame: Frame
    }

    /// Spatial AX operations require unique geometry even if two titles differ.
    /// Re-evaluate with the live list when committing a write or disclosing a read.
    static func isCurrent(_ target: Surface, among surfaces: [Surface]) -> Bool {
        let peers = surfaces.filter {
            $0.key.pid == target.key.pid && target.frame.matches($0.frame.bounds, tolerance: 3)
        }
        return peers.count == 1 && peers[0].key == target.key &&
            peers[0].frame.bounds == target.frame.bounds && peers[0].frame.title == target.frame.title
    }

    /// Called with one app's visible layer-zero surfaces. A visual association is
    /// best-effort and never upgrades to a write binding. When frames collide,
    /// require a complete one-to-one correspondence, independent of stack order.
    static func attachment(to root: Frame, among surfaces: [Surface], inventory: [Frame]?) -> AgentPointer.WindowKey? {
        let peers = surfaces.filter { root.matches($0.frame.bounds, tolerance: 3) }
        guard !peers.isEmpty else { return nil }
        let roots = inventory?.filter { root.matches($0.bounds, tolerance: 3) }
        if peers.count == 1 {
            guard roots == nil || roots?.count == 1, root.matches(peers[0].frame.bounds) else { return nil }
            if let title = root.title, !title.isEmpty, let other = peers[0].frame.title, title != other { return nil }
            return peers[0].key
        }
        guard let roots, roots.count == peers.count,
              let title = root.title, !title.isEmpty,
              roots.contains(where: { $0.bounds == root.bounds && $0.title == title }) else { return nil }
        let names = Set(roots.compactMap(\.title))
        guard names.count == roots.count, !names.contains(""),
              roots.allSatisfy({ candidate in
                  peers.contains { $0.frame.title == candidate.title && candidate.matches($0.frame.bounds) }
              }) else { return nil }
        return peers.first { $0.frame.title == title && root.matches($0.frame.bounds) }?.key
    }

    /// "Other" can be unambiguous in AX even if no cursor can be placed.
    /// Require both non-minimized AX windows to be represented on this Space.
    static func otherIndex(focused: Int, roots: [Frame], surfaces: [Surface]) -> Int? {
        guard roots.count == 2, roots.indices.contains(focused), surfaces.count == 2,
              surfaces[0].key.pid == surfaces[1].key.pid, surfaces[0].key.id != surfaces[1].key.id
        else { return nil }
        func compatible(_ root: Frame, _ surface: Surface) -> Bool {
            if let title = root.title, !title.isEmpty, let other = surface.frame.title, title != other { return false }
            return root.matches(surface.frame.bounds)
        }
        for i in 0...1 where compatible(roots[0], surfaces[i]) && compatible(roots[1], surfaces[1 - i]) {
            return 1 - focused
        }
        return nil
    }

    /// AXIdentifier may name a class of tabs, or be omitted by the app. Keep
    /// only unique identifiers from a complete scan as supplementary evidence.
    static func uniqueIdentifiers(_ values: [String?], partial: Bool) -> [String?] {
        guard !partial else { return Array(repeating: nil, count: values.count) }
        let counts = Dictionary(values.compactMap { $0 }.map { ($0, 1) }, uniquingKeysWith: +)
        return values.map { value in
            guard let value, !value.isEmpty, value.utf8.count <= 256, counts[value] == 1 else { return nil }
            return value
        }
    }
}
