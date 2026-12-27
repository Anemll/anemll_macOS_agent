import AppKit
import QuartzCore

/// One per server session. Only agent activity can show the panel.
@MainActor
final class CursorOverlay {
    var onActivity: ((AgentPointer.Activity?) -> Void)?
    lazy var pointer = AgentPointer { [weak self] position, activity in
        DispatchQueue.main.async {
            self?.present(position, activity: activity)
        }
    }

    var enabled = true {
        didSet {
            if !enabled { hide() }
            else if let position = pointer.snapshot() { present(position, activity: .move) }
            else { pointer.reportOverlay("idle") }
        }
    }

    private var panel: CursorPanel?
    private var tracking: Task<Void, Never>?
    private var motion: Task<Void,Never>?
    private var idleDeadline = ContinuousClock.now
    private var visualPosition: AgentPointer.Position?
    private var activity: AgentPointer.Activity = .move
    private var preserveActionUntil = ContinuousClock.now
    // The label can extend to either side of the tip. Reserve room for the
    // measured caption, its padding, the 15-point gap and the outside stroke.
    private let size = NSSize(width: 256, height: 104)
    private lazy var view = AgentCursorView(frame: NSRect(origin: .zero, size: size))

    func stop() {
        enabled = false
        panel = nil
        ScreenAndInput.overlayWindowID = nil
    }

    private func hide() {
        motion?.cancel()
        motion = nil
        tracking?.cancel()
        tracking = nil
        visualPosition = nil
        panel?.orderOut(nil)
        pointer.reportOverlay(enabled ? "idle" : "disabled")
        onActivity?(nil)
    }

    func indicateRead(from start: AgentPointer.Position?, to end: AgentPointer.Position) {
        present(end,activity:.read,origin:start)
    }

    func indicateAction(to end: AgentPointer.Position, activity: AgentPointer.Activity = .press) {
        present(end,activity:activity,origin:visualPosition,force:true)
    }

    private func present(_ position: AgentPointer.Position, activity: AgentPointer.Activity,
                         origin: AgentPointer.Position? = nil, force: Bool = false) {
        guard enabled, force || activity == .read || pointer.snapshot() == position else { return }
        idleDeadline = .now + .seconds(6)
        // Pi captures the result immediately after a scroll. Keep the direction
        // and the real action point visible through that verification read.
        if origin == nil, activity == .read, visualPosition?.surface == position.surface,
           self.activity != .read, .now < preserveActionUntil, panel?.isVisible == true { return }
        if activity != .read { preserveActionUntil = .now + .milliseconds(1500) }
        let from = origin ?? visualPosition
        motion?.cancel()
        motion = nil
        visualPosition = position
        self.activity = activity
        onActivity?(activity)
        if let from, let surface = from.surface, surface == position.surface,
           (origin != nil || panel?.isVisible == true),
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           let a = AgentPointer.screenPoint(for:from), let b = AgentPointer.screenPoint(for:position),
           hypot(b.x-a.x,b.y-a.y) > 12, AgentPointer.feedback(for:position) != nil {
            // Animate only feedback. HTTP actions and the logical pointer never
            // wait for the drawing, and each frame rechecks window occlusion.
            place(from)
            let started = ContinuousClock.now
            motion = Task { [weak self] in
                while true {
                    do { try await Task.sleep(for:.milliseconds(16)) } catch { return }
                    guard let self, !Task.isCancelled else { return }
                    let t = Double(started.duration(to:.now) / .milliseconds(180))
                    if t >= 1 {
                        self.motion = nil
                        self.arrive(position)
                        return
                    }
                    let eased = t * t * (3 - 2*t)
                    let point = CGPoint(x:a.x + (b.x-a.x)*eased,y:a.y + (b.y-a.y)*eased)
                    self.place(.screen(point,surface:surface))
                }
            }
        } else { arrive(position) }
        guard tracking == nil else { return }
        // Re-read the target window while visible, so a stationary agent follows a window
        // that the user moves. No global event monitor or physical mouse polling.
        tracking = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                guard .now < self.idleDeadline, let position = self.visualPosition else {
                    self.hide()
                    return
                }
                if self.motion == nil { self.place(position) }
            }
        }
    }

    private func arrive(_ position: AgentPointer.Position) {
        place(position)
        if activity == .press, panel?.isVisible == true { view.pulse() }
    }

    private func place(_ position: AgentPointer.Position) {
        guard let feedback = AgentPointer.feedback(for: position), let primary = NSScreen.screens.first else {
            // Keep tracking through temporary occlusion. Never promote a hidden target
            // to an unscoped, always-on-top cursor.
            if panel?.isVisible == true { panel?.orderOut(nil) }
            pointer.reportOverlay("obscured", activity: activity, target: position.surface)
            return
        }
        let point = feedback.point
        let desired = CGRect(x: floor(point.x - size.width / 2), y: floor(point.y - size.height / 2),
                             width: size.width, height: size.height)
        let visible = desired.intersection(feedback.bounds)
        // Quartz and the flipped drawing view both use top-left coordinates.
        let frame = NSRect(x: visible.minX, y: primary.frame.maxY - visible.maxY,
                           width: visible.width, height: visible.height)
        let window = panel ?? makePanel()
        let level = NSWindow.Level(rawValue: feedback.layer)
        if window.level != level {
            window.orderOut(nil)
            window.level = level
        }
        if window.frame != frame { window.setFrame(frame, display: false) }
        view.orient(tip: NSPoint(x: point.x - visible.minX, y: point.y - visible.minY), activity: activity)
        if let target = position.surface, !window.isVisible || feedback.needsOrdering {
            // Use the target's actual order, including for inactive apps and menus.
            window.order(.above, relativeTo: Int(target.id))
        } else if !window.isVisible {
            window.order(.above, relativeTo: 0)  // Empty desktop, below application windows.
        }
        pointer.reportOverlay(window.isVisible ? "visible" : "obscured", activity: activity, target: position.surface)
    }

    private func makePanel() -> CursorPanel {
        let window = CursorPanel(contentRect: view.bounds, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.isExcludedFromWindowsMenu = true
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.collectionBehavior = [.fullScreenAuxiliary, .stationary, .ignoresCycle]
        if #unavailable(macOS 15) { window.sharingType = .none }
        view.wantsLayer = true
        view.layer?.masksToBounds = true
        window.contentView = view
        window.setAccessibilityElement(false)
        panel = window
        ScreenAndInput.overlayWindowID = CGWindowID(exactly: window.windowNumber)
        return window
    }
}

private final class CursorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class AgentCursorView: NSView {
    private let blue = NSColor(srgbRed: 0.10, green: 0.35, blue: 0.92, alpha: 1)
    private var left = false
    private var up = false
    private var tip = NSPoint.zero
    private var activity: AgentPointer.Activity = .move
    private var caption: String {
        activity == .move ? "Agent" : "Agent · " + compactCaption
    }
    private var compactCaption: String {
        switch activity {
        case .up: return "Scroll ↑"
        case .down: return "Scroll ↓"
        case .left: return "Scroll ←"
        case .right: return "Scroll →"
        case .read: return "Read"
        case .press: return "Click"
        case .edit: return "Edit"
        case .limit: return "Limit"
        case .move: return "Agent"
        }
    }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func orient(tip: NSPoint, activity: AgentPointer.Activity) {
        let left = bounds.width - tip.x < 122 && tip.x > bounds.midX
        let up = bounds.height - tip.y < 46 && tip.y > bounds.midY
        guard tip != self.tip || left != self.left || up != self.up || activity != self.activity else { return }
        self.activity = activity
        self.tip = tip
        self.left = left
        self.up = up
        layer?.sublayers?.forEach { $0.position = tip }
        needsDisplay = true
    }

    func pulse() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let ring = CAShapeLayer()
        ring.bounds = CGRect(x: 0, y: 0, width: 42, height: 42)
        ring.position = tip
        ring.path = CGPath(ellipseIn: ring.bounds, transform: nil)
        ring.strokeColor = blue.cgColor
        ring.fillColor = nil
        ring.lineWidth = 2.5
        layer?.addSublayer(ring)
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.35
        grow.toValue = 1
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        let animation = CAAnimationGroup()
        animation.animations = [grow, fade]
        animation.duration = 0.32
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.opacity = 0
        CATransaction.begin()
        CATransaction.setCompletionBlock { ring.removeFromSuperlayer() }
        ring.add(animation, forKey: "press")
        CATransaction.commit()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.34)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        func point(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            NSPoint(x: tip.x + (left ? -x : x), y: tip.y + (up ? -y : y))
        }

        let arrow = NSBezierPath()
        arrow.move(to: tip)
        arrow.line(to: point(20, 13))
        arrow.line(to: point(10, 14))
        arrow.line(to: point(5, 23))
        arrow.close()
        arrow.lineJoinStyle = .round
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.white
        ]
        var label = NSAttributedString(string: caption, attributes: attributes)
        let room = (left ? tip.x : bounds.width - tip.x) - 17
        if ceil(label.size().width) + 16 > room { label = NSAttributedString(string: compactCaption, attributes: attributes) }
        let width = ceil(label.size().width) + 16
        let origin = point(left ? width + 15 : 15, up ? 40 : 19)
        let badge = NSBezierPath(roundedRect: NSRect(origin: origin, size: NSSize(width: width, height: 21)),
                                 xRadius: 10.5, yRadius: 10.5)
        NSColor.white.setStroke()
        let fits = bounds.contains(badge.bounds.insetBy(dx: -2, dy: -2))
        for shape in fits ? [arrow, badge] : [arrow] {
            shape.lineWidth = 3.5
            shape.stroke()
        }
        NSShadow().set()
        blue.setFill()
        arrow.fill()
        guard fits else { return }
        badge.fill()
        label.draw(at: NSPoint(x: badge.bounds.midX - label.size().width / 2,
                               y: badge.bounds.midY - label.size().height / 2))
    }
}
