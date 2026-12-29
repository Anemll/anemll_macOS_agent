import AppKit
import AVFoundation
import Combine
import ServiceManagement
import SwiftUI

// A nonactivating panel can own the text cursor while the user's terminal
// remains the foreground application. Never send events to that terminal.
@MainActor
final class CommandPanel: NSPanel {
    private let voice: VoiceControl
    private var sizing: AnyCancellable?
    private var displayChanges: AnyCancellable?
    private var keyObservers: [NSObjectProtocol] = []
    private var idleCollapseTimer: DispatchWorkItem?
    private var hoverExpandTimer: DispatchWorkItem?
    private var hoverCollapseTimer: DispatchWorkItem?
    private var panelHovering = false
    private var hoveringCollapsedMic = false
    private var draggingCollapsedPill = false
    private var menuTracking = false
    private var pinnedToPill = false
    private var expandedByHover = false
    private var suppressHoverExpandUntilExit = false
    var autoCollapseDelay: TimeInterval = 6.0
    var hoverExpandDelay: TimeInterval = 0.22
    var hoverCollapseDelay: TimeInterval = 0.75
    private let preferences: UserDefaults
    private static let placementKey = "CommandPanelPlacement"
    private var anchor: NSPoint?
    let reply = ReplyBubble()

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(voice: VoiceControl, preferences: UserDefaults = .standard) {
        self.voice = voice
        self.preferences = preferences
        super.init(contentRect:NSRect(x:0,y:0,width:256,height:52),
                   styleMask:[.borderless,.nonactivatingPanel,.fullSizeContentView],
                   backing:.buffered,defer:false)
        title = "ANEMLL Command"
        identifier = NSUserInterfaceItemIdentifier("ANEMLL.commandPanel")
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = false
        collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.transient,.ignoresCycle]
        // Keep visible to macOS Screen Sharing & screen recordings on macOS 15+;
        // ScreenCaptureBackend already excludes our PID via SCContentFilter.
        if #unavailable(macOS 15) { sharingType = .none }
        displayChanges = NotificationCenter.default.publisher(for:NSApplication.didChangeScreenParametersNotification)
            .receive(on:RunLoop.main).sink { [weak self] _ in
                guard let self, self.isVisible else { return }
                self.restorePosition()
            }
        voice.closePanel = { [weak self] in
            self?.cancelCollapseTimers()
            self?.pinnedToPill = false
            self?.expandedByHover = false
            self?.suppressHoverExpandUntilExit = false
            self?.panelHovering = false
            self?.hoveringCollapsedMic = false
            self?.draggingCollapsedPill = false
            self?.voice.setHUDCollapsed(false)
            self?.orderOut(nil)
        }
        voice.collapseHUDOnMute = { [weak self] in
            guard let self, self.isVisible, self.voice.autoCollapseHUD, self.voice.transcript.isEmpty else { return }
            self.collapseToPill(manual: self.pinnedToPill)
        }
        voice.isPanelVisible = { [weak self] in self?.isVisible ?? false }
        voice.showReply = { [weak self] text in
            guard let self, isVisible || voice.pushToTalkBackground || voice.isAutoScrolling else { return }
            self.presentReplyBubble(text: text, phase: self.inferredReplyPhase(), turnID: self.voice.replyTurnID)
        }
        voice.presentReply = { [weak self] presentation in
            guard let self, isVisible || voice.pushToTalkBackground || voice.isAutoScrolling else { return }
            self.presentReplyBubble(
                text: presentation.text,
                phase: Self.bubblePhase(for: presentation.phase),
                turnID: presentation.turnID
            )
        }
        voice.hideReply = { [weak self] in self?.reply.hide() }
        voice.releasePanelFocus = { [weak self] in
            guard let self, self.isKeyWindow else { return }
            self.orderOut(nil)
            self.orderFrontRegardless()
            self.refreshIdleCollapseTimer()
        }
        reply.onVisibilityChange = { [weak self] _ in
            self?.refreshIdleCollapseTimer()
        }
        let nc = NotificationCenter.default
        keyObservers = [
            nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: self, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.expandedByHover = false
                    self.hoverCollapseTimer?.cancel()
                    self.hoverCollapseTimer = nil
                    self.refreshIdleCollapseTimer()
                }
            },
            nc.addObserver(forName: NSWindow.didResignKeyNotification, object: self, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshIdleCollapseTimer() }
            },
            nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.menuTracking = true
                    self.hoverCollapseTimer?.cancel()
                    self.hoverCollapseTimer = nil
                    self.idleCollapseTimer?.cancel()
                    self.idleCollapseTimer = nil
                }
            },
            nc.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.menuTracking = false
                    self.refreshHoverTimers()
                    self.refreshIdleCollapseTimer()
                }
            }
        ]
    }

    deinit {
        idleCollapseTimer?.cancel()
        hoverExpandTimer?.cancel()
        hoverCollapseTimer?.cancel()
        for obs in keyObservers { NotificationCenter.default.removeObserver(obs) }
    }

    private func cancelCollapseTimers() {
        idleCollapseTimer?.cancel()
        idleCollapseTimer = nil
        hoverExpandTimer?.cancel()
        hoverExpandTimer = nil
        hoverCollapseTimer?.cancel()
        hoverCollapseTimer = nil
    }

    private static func bubblePhase(for phase: VoiceControl.ReplyPhase) -> ReplyBubble.Phase {
        switch phase {
        case .listening: return .listening
        case .processing: return .processing
        case .reply: return .reply
        case .confirmation: return .confirmation
        case .autoScroll: return .autoScroll
        }
    }

    private func inferredReplyPhase() -> ReplyBubble.Phase {
        if voice.awaitingAnswer { return .confirmation }
        if voice.isAutoScrolling { return .autoScroll }
        if voice.pushToTalkHolding { return .listening }
        if voice.phase == .finishing || voice.phase == .interpreting { return .processing }
        return .reply
    }

    private func presentReplyBubble(text: String, phase: ReplyBubble.Phase, turnID: UUID) {
        let effectivePhase: ReplyBubble.Phase
        if voice.awaitingAnswer {
            effectivePhase = .confirmation
        } else if voice.isAutoScrolling && phase != .listening && phase != .processing {
            effectivePhase = .autoScroll
        } else {
            effectivePhase = phase
        }
        let guidedNotice: ReplyBubble.GuidedNotice? = (effectivePhase == .confirmation && voice.guidedMode) ? .init(
            onTurnOff: { [weak self] in
                self?.voice.setGuidedMode(false)
            },
            onOpenSettings: { [weak self] in
                self?.voice.openSettingsPopover?()
            }
        ) : nil
        let confirmActions: ReplyBubble.ConfirmActions?
        if effectivePhase == .confirmation {
            confirmActions = .init(
                primaryTitle: voice.pendingOptionCount == 2 ? "1st" : "Yes",
                secondaryTitle: voice.pendingOptionCount == 2 ? "2nd" : nil,
                cancelTitle: voice.pendingOptionCount == 2 ? "Cancel" : "No",
                listeningText: (voice.voiceSession || voice.listeningForPendingAnswer) ? "🎙 Listening…" : nil,
                primaryIsGreen: true,
                cancelIsRed: false,
                onPrimary: { [weak self] in
                    guard let self else { return }
                    if self.voice.pendingOptionCount == 2 {
                        self.voice.answerPending(optionIndex: 0)
                    } else {
                        self.voice.answerPending(approve: true)
                    }
                },
                onSecondary: voice.pendingOptionCount == 2 ? { [weak self] in
                    self?.voice.answerPending(optionIndex: 1)
                } : nil,
                onCancel: { [weak self] in
                    self?.voice.answerPending(approve: false)
                }
            )
        } else if effectivePhase == .autoScroll {
            confirmActions = .init(
                primaryTitle: "Slower",
                secondaryTitle: "Faster",
                cancelTitle: "Stop",
                listeningText: (voice.voiceSession || voice.autoScrollListening) ? "🎙 Say “stop”" : "Esc to stop",
                primaryIsGreen: false,
                cancelIsRed: true,
                onPrimary: { [weak self] in
                    _ = self?.voice.adjustAutoScroll(action: "slower")
                },
                onSecondary: { [weak self] in
                    _ = self?.voice.adjustAutoScroll(action: "faster")
                },
                onCancel: { [weak self] in
                    self?.voice.stopAutoScroll(reason: "Stopped scrolling.")
                }
            )
        } else {
            confirmActions = nil
        }
        let stayUp = effectivePhase != .reply
        reply.show(
            text,
            on: screen ?? NSScreen.main,
            phase: effectivePhase,
            turnID: turnID,
            untilAnswered: stayUp,
            guidedNotice: guidedNotice,
            confirmActions: confirmActions
        )
    }

    func present(makeKey shouldMakeKey: Bool = true, startCollapsed: Bool = false) {
        cancelCollapseTimers()
        expandedByHover = false
        suppressHoverExpandUntilExit = false
        let collapsed = startCollapsed && voice.autoCollapseHUD
        pinnedToPill = collapsed
        voice.setHUDCollapsed(collapsed)
        if !isVisible {
            restorePosition()
            let host = NSHostingView(rootView: CommandEntry(
                voice: voice,
                onHoverChange: { [weak self] hovering in self?.setHovering(hovering) },
                onMicHoverChange: { [weak self] hovering in self?.setHoveringCollapsedMic(hovering) },
                onPillDragChange: { [weak self] dragging in self?.setDraggingCollapsedPill(dragging) },
                onCollapse: { [weak self] in self?.collapseToPill() },
                onExpand: { [weak self] focusInput in self?.expandFromPill(focusInput: focusInput) },
                shouldAutoFocus: { [weak self] in self?.isKeyWindow ?? false }
            ))
            host.sizingOptions = [.intrinsicContentSize]
            contentView = host
            sizing = voice.$phase.combineLatest(voice.$transcript, voice.$status, voice.$outcome)
                .combineLatest(voice.$tabChoice, voice.$qwenStatus, voice.$qwenActiveKind)
                .combineLatest(voice.$feedbackID, voice.$recentCommands, voice.$guidedMode)
                .combineLatest(voice.$pushToTalkHolding, voice.$hudCollapsed, voice.$autoCollapseHUD)
                .receive(on: RunLoop.main)
                .sink { [weak self, weak host] _ in
                    guard let self, let host, self.isVisible else { return }
                    self.refreshIdleCollapseTimer()
                    host.layoutSubtreeIfNeeded()
                    self.resize(to: host.intrinsicContentSize)
                }
        }
        if collapsed && isKeyWindow {
            orderOut(nil)
        }
        orderFrontRegardless()
        if shouldMakeKey && !collapsed {
            makeKey()
            voice.requestInputFocus()
        }
        if let host = contentView as? NSHostingView<CommandEntry> {
            host.layoutSubtreeIfNeeded()
            resize(to: host.intrinsicContentSize)
        }
        refreshHoverTimers()
        refreshIdleCollapseTimer()
    }

    func setHovering(_ hovering: Bool) {
        panelHovering = hovering
        if !hovering {
            hoveringCollapsedMic = false
            suppressHoverExpandUntilExit = false
        }
        refreshHoverTimers()
        refreshIdleCollapseTimer()
    }

    func setHoveringCollapsedMic(_ hovering: Bool) {
        hoveringCollapsedMic = hovering
        refreshHoverTimers()
    }

    func setDraggingCollapsedPill(_ dragging: Bool) {
        draggingCollapsedPill = dragging
        refreshHoverTimers()
    }

    private func refreshHoverTimers() {
        hoverExpandTimer?.cancel()
        hoverExpandTimer = nil
        hoverCollapseTimer?.cancel()
        hoverCollapseTimer = nil
        guard isVisible else { return }
        if voice.hudCollapsed {
            guard panelHovering,
                  !hoveringCollapsedMic,
                  !draggingCollapsedPill,
                  !suppressHoverExpandUntilExit else { return }
            let expand = { [weak self] in
                guard let self,
                      self.isVisible,
                      self.voice.hudCollapsed,
                      self.panelHovering,
                      !self.hoveringCollapsedMic,
                      !self.draggingCollapsedPill,
                      !self.suppressHoverExpandUntilExit else { return }
                self.expandFromPillForHover()
            }
            if hoverExpandDelay <= 0 {
                expand()
            } else {
                let item = DispatchWorkItem(block: expand)
                hoverExpandTimer = item
                DispatchQueue.main.asyncAfter(deadline: .now() + hoverExpandDelay, execute: item)
            }
            return
        }
        guard expandedByHover,
              !panelHovering,
              !isKeyWindow,
              !menuTracking,
              voice.tabChoice == nil,
              voice.feedbackID == nil,
              (voice.transcript.isEmpty || voice.voiceSession) else { return }
        let collapse = { [weak self] in
            guard let self,
                  self.isVisible,
                  !self.voice.hudCollapsed,
                  self.expandedByHover,
                  !self.panelHovering,
                  !self.isKeyWindow,
                  !self.menuTracking,
                  self.voice.tabChoice == nil,
                  self.voice.feedbackID == nil,
                  (self.voice.transcript.isEmpty || self.voice.voiceSession) else { return }
            self.collapseToPill(manual: self.pinnedToPill, fromHoverExit: true)
        }
        if hoverCollapseDelay <= 0 {
            collapse()
        } else {
            let item = DispatchWorkItem(block: collapse)
            hoverCollapseTimer = item
            DispatchQueue.main.asyncAfter(deadline: .now() + hoverCollapseDelay, execute: item)
        }
    }

    private func expandFromPillForHover() {
        cancelCollapseTimers()
        guard isVisible, voice.hudCollapsed else { return }
        expandedByHover = true
        voice.setHUDCollapsed(false)
        if let host = contentView as? NSHostingView<CommandEntry> {
            host.layoutSubtreeIfNeeded()
            resize(to: host.intrinsicContentSize)
        }
        orderFrontRegardless()
    }

    func collapseToPill(manual: Bool = true, fromHoverExit: Bool = false) {
        cancelCollapseTimers()
        guard isVisible else { return }
        pinnedToPill = manual
        expandedByHover = false
        if manual && !fromHoverExit && panelHovering {
            suppressHoverExpandUntilExit = true
        }
        if isKeyWindow {
            orderOut(nil)
            orderFrontRegardless()
        }
        voice.setHUDCollapsed(true)
        if let host = contentView as? NSHostingView<CommandEntry> {
            host.layoutSubtreeIfNeeded()
            resize(to: host.intrinsicContentSize)
        }
    }

    func expandFromPill(focusInput: Bool = true) {
        cancelCollapseTimers()
        expandedByHover = false
        pinnedToPill = false
        suppressHoverExpandUntilExit = false
        guard isVisible else {
            present(makeKey: focusInput)
            return
        }
        voice.setHUDCollapsed(false)
        if let host = contentView as? NSHostingView<CommandEntry> {
            host.layoutSubtreeIfNeeded()
            resize(to: host.intrinsicContentSize)
        }
        orderFrontRegardless()
        if focusInput {
            makeKey()
            voice.requestInputFocus()
        }
        refreshIdleCollapseTimer()
    }

    private func isIdleForCollapse(ignoreKeyAndHover: Bool) -> Bool {
        guard isVisible,
              voice.phase == .idle,
              voice.transcript.isEmpty,
              !voice.voiceSession,
              !voice.awaitingAnswer,
              !voice.isAutoScrolling,
              !voice.pushToTalkHolding,
              voice.tabChoice == nil,
              voice.feedbackID == nil else { return false }
        if !ignoreKeyAndHover {
            if panelHovering || isKeyWindow || menuTracking || reply.isVisible { return false }
        }
        return true
    }

    private func canStayPinnedAsPill() -> Bool {
        guard isVisible,
              voice.tabChoice == nil,
              voice.feedbackID == nil else { return false }
        return true
    }

    func refreshIdleCollapseTimer() {
        idleCollapseTimer?.cancel()
        idleCollapseTimer = nil
        guard isVisible else { return }
        if voice.hudCollapsed {
            // When started via hands-free shortcut or manually collapsed to pill, stay compact
            // throughout listening and execution unless hovered, clicked, or a panel-only banner
            // (tab choice / feedback) requires attention. Auto-collapsed idle pills unfold on activity.
            let shouldUnfold = pinnedToPill
                ? !canStayPinnedAsPill()
                : !isIdleForCollapse(ignoreKeyAndHover: true)
            if shouldUnfold {
                expandFromPill(focusInput: false)
            }
            return
        }
        if expandedByHover {
            refreshHoverTimers()
            return
        }
        guard voice.autoCollapseHUD,
              autoCollapseDelay > 0,
              isIdleForCollapse(ignoreKeyAndHover: false) else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.voice.autoCollapseHUD,
                  !self.voice.hudCollapsed,
                  self.isIdleForCollapse(ignoreKeyAndHover: false) else { return }
            self.collapseToPill(manual: false)
        }
        idleCollapseTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + autoCollapseDelay, execute: item)
    }

    private func displayID(_ screen:NSScreen) -> Int? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue
    }

    // Use the top center as an anchor. Temporary transcript/feedback growth
    // can push the panel away from an edge without changing its saved position.
    static func placement(_ point:NSPoint,size:NSSize,in area:NSRect) -> NSRect {
        NSRect(x:max(area.minX,min(round(point.x - size.width / 2),area.maxX - size.width)),
               y:max(area.minY,min(round(point.y - size.height),area.maxY - size.height)),
               width:size.width,height:size.height)
    }

    private func restorePosition() {
        let saved = preferences.dictionary(forKey:Self.placementKey)
        let prior = NSScreen.screens.first { displayID($0) == saved?["display"] as? Int }
        guard let display = prior ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let area = display.visibleFrame
        let inset = min(124,max(6,area.height - 330))
        var point = NSPoint(x:area.midX,y:area.maxY - inset)
        if prior != nil, let x = saved?["x"] as? Double, let y = saved?["y"] as? Double,
           (0...1).contains(x), (0...1).contains(y) {
            point = NSPoint(x:area.minX + area.width*x,y:area.minY + area.height*y)
        }
        anchor = point
        setFrame(Self.placement(point,size:frame.size,in:area),display:isVisible)
    }

    func dragPanel(to point:NSPoint, pointer:NSPoint) {
        guard let display = NSScreen.screens.first(where:{ $0.frame.contains(pointer) }) ?? screen else { return }
        let area = display.visibleFrame
        let next = Self.placement(point,size:frame.size,in:area)
        anchor = NSPoint(x:next.midX,y:next.maxY)
        setFrameOrigin(next.origin)
    }

    func savePosition() {
        guard let screen, let id = displayID(screen) else { return }
        let area = screen.visibleFrame
        preferences.set(["display":id,"x":(frame.midX-area.minX)/area.width,
                         "y":(frame.maxY-area.minY)/area.height],forKey:Self.placementKey)
    }

    func resetPosition() {
        preferences.removeObject(forKey:Self.placementKey)
        restorePosition()
    }

    private func resize(to size: NSSize) {
        guard size != frame.size, size.width > 0, size.height > 0, let area = (screen ?? NSScreen.main)?.visibleFrame else { return }
        setFrame(Self.placement(anchor ?? NSPoint(x:frame.midX,y:frame.maxY),size:size,in:area),display:true)
        invalidateShadow()
    }

    override func cancelOperation(_ sender: Any?) { voice.cancel() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 53 { voice.cancel(); return true }
        return super.performKeyEquivalent(with:event)
    }
}

// Only this grip owns drag gestures. The editor keeps normal text selection,
// and a first click on the grip never makes the panel the active app.
private struct PanelGrip: NSViewRepresentable {
    func makeNSView(context:Context) -> GripView { GripView(frame:.zero) }
    func updateNSView(_ nsView:GripView,context:Context) {}

    final class GripView: NSView {
        private var offset: NSPoint?
        private var moved = false
        override init(frame:NSRect) {
            super.init(frame:frame)
            identifier = NSUserInterfaceItemIdentifier("ANEMLL.commandGrip")
            toolTip = "Drag to move · Double-click to reset"
            setAccessibilityLabel("Move command panel")
        }
        required init?(coder:NSCoder) { nil }
        override func acceptsFirstMouse(for event:NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds,cursor:.openHand) }
        override func draw(_ dirtyRect:NSRect) {
            NSColor.white.withAlphaComponent(0.58).setFill()
            for x in [-2.3,2.3] {
                for y in [-4.6,0,4.6] {
                    NSBezierPath(ovalIn:NSRect(x:bounds.midX+x-1.2,y:bounds.midY+y-1.2,width:2.4,height:2.4)).fill()
                }
            }
        }
        override func mouseDown(with event:NSEvent) {
            guard let panel = window as? CommandPanel else { return }
            if event.clickCount == 2 { offset = nil; panel.resetPosition(); return }
            moved = false
            offset = NSPoint(x:panel.frame.width/2 - event.locationInWindow.x,
                             y:panel.frame.height - event.locationInWindow.y)
        }
        override func mouseDragged(with event:NSEvent) {
            guard let panel = window as? CommandPanel, let offset else { return }
            let p = panel.convertPoint(toScreen:event.locationInWindow)
            panel.dragPanel(to:NSPoint(x:p.x+offset.x,y:p.y+offset.y),pointer:p)
            moved = true
        }
        override func mouseUp(with event:NSEvent) {
            if moved { (window as? CommandPanel)?.savePosition() }
            offset = nil
            moved = false
        }
    }
}

// Transparent interaction surface for the collapsed HUD pill:
// click unfolds + focuses input, drag moves the panel without stealing app focus, double-click resets position.
private struct CollapsedPillDragSurface: NSViewRepresentable {
    let onTap: () -> Void
    var onDragChange: (Bool) -> Void = { _ in }
    func makeNSView(context: Context) -> PillDragView {
        let v = PillDragView(frame: .zero)
        v.onTap = onTap
        v.onDragChange = onDragChange
        return v
    }
    func updateNSView(_ nsView: PillDragView, context: Context) {
        nsView.onTap = onTap
        nsView.onDragChange = onDragChange
    }

    final class PillDragView: NSView {
        var onTap: (() -> Void)?
        var onDragChange: ((Bool) -> Void)?
        private var offset: NSPoint?
        private var startScreen: NSPoint?
        private var moved = false
        override init(frame: NSRect) {
            super.init(frame: frame)
            identifier = NSUserInterfaceItemIdentifier("ANEMLL.hudCollapsedDrag")
            toolTip = "Hover or click to expand · Drag to move · Double-click to reset"
            setAccessibilityLabel("Expand or move ANEMLL command pill")
        }
        required init?(coder: NSCoder) { nil }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
        override func mouseDown(with event: NSEvent) {
            guard let panel = window as? CommandPanel else { return }
            if event.clickCount == 2 {
                offset = nil
                startScreen = nil
                moved = false
                onDragChange?(false)
                panel.resetPosition()
                return
            }
            moved = false
            onDragChange?(true)
            startScreen = panel.convertPoint(toScreen: event.locationInWindow)
            offset = NSPoint(x: panel.frame.width / 2 - event.locationInWindow.x,
                             y: panel.frame.height - event.locationInWindow.y)
        }
        override func mouseDragged(with event: NSEvent) {
            guard let panel = window as? CommandPanel, let offset else { return }
            let p = panel.convertPoint(toScreen: event.locationInWindow)
            if !moved, let s = startScreen, hypot(p.x - s.x, p.y - s.y) < 3.0 {
                return
            }
            panel.dragPanel(to: NSPoint(x: p.x + offset.x, y: p.y + offset.y), pointer: p)
            moved = true
        }
        override func mouseUp(with event: NSEvent) {
            onDragChange?(false)
            if moved {
                (window as? CommandPanel)?.savePosition()
            } else if event.clickCount == 1 {
                onTap?()
            }
            offset = nil
            startScreen = nil
            moved = false
        }
    }
}

private extension View {
    func commandGlass(radius: CGFloat = 20) -> some View {
        let shape = RoundedRectangle(cornerRadius:radius,style:.continuous)
        return background(.regularMaterial,in:shape)
            .background(Color(white:0.18).opacity(0.78),in:shape)
            .overlay(shape.strokeBorder(.white.opacity(0.18),lineWidth:0.75))
    }
}

private struct CommandEntry: View {
    @ObservedObject var voice: VoiceControl
    var onHoverChange: (Bool) -> Void = { _ in }
    var onMicHoverChange: (Bool) -> Void = { _ in }
    var onPillDragChange: (Bool) -> Void = { _ in }
    var onCollapse: () -> Void = {}
    var onExpand: (Bool) -> Void = { _ in }
    var shouldAutoFocus: () -> Bool = { true }
    @FocusState private var focused: Bool
    @State private var hovering = false
    @State private var overMic = false
    @State private var showHistory = false
    @State private var expandedWhyID: String? = nil

    private var listening: Bool { voice.phase == .listening }
    private var busy: Bool { voice.phase == .finishing || voice.phase == .interpreting }
    private var error: Bool { voice.outcome == .error }
    private var hasText: Bool { !voice.transcript.isEmpty }

    var body: some View {
        Group {
            if voice.hudCollapsed {
                collapsedPill
            } else {
                expandedContent
            }
        }
        .padding(8)
        .fixedSize()
        .contentShape(Rectangle())
        .onHover { over in
            hovering = over
            onHoverChange(over)
        }
        .foregroundStyle(.white.opacity(0.94))
        .environment(\.colorScheme, .dark)
        .onExitCommand { voice.cancel() }
    }

    private var collapsedPill: some View {
        let latestNeedsAttention = voice.recentCommands.first.map { $0.status == "failed" || $0.status == "awaiting_clarification" || $0.status == "blocked" } ?? false
        let lostConnection = voice.qwenTest && voice.qwenAvailability.unavailable
        let starting = voice.phase == .requesting
        let isVision = voice.qwenActiveKind == "Qwen VL" || voice.qwenActiveKind == "API VL"
        let dotColor: Color = {
            if listening { return .green }
            if busy || starting { return .cyan }
            if lostConnection { return .red }
            if latestNeedsAttention { return .orange }
            if voice.qwenTest && voice.qwenAvailability == .online { return .green }
            return voice.qwenTest ? .orange : .cyan
        }()
        let pillText: String = {
            if listening { return "Listening" }
            if busy { return isVision ? "Vision…" : "Working…" }
            if starting { return "Starting…" }
            return latestNeedsAttention ? "Retry" : "ANEMLL"
        }()
        let pillTextColor: Color = {
            if listening { return .green }
            if busy || starting { return .cyan }
            if latestNeedsAttention { return .orange }
            return .white.opacity(0.92)
        }()
        let borderColor: Color = {
            if listening { return Color.green.opacity(0.75) }
            if busy || starting { return Color.cyan.opacity(0.75) }
            if lostConnection { return Color.red.opacity(0.75) }
            if latestNeedsAttention { return Color.orange.opacity(0.75) }
            return Color.clear
        }()
        let buttonIcon = busy ? "stop.fill" : (listening || starting ? "mic.fill" : "mic.slash.fill")
        let buttonTint: Color = (listening || starting) ? .green : .red
        return HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().interpolation(.high).frame(width: 18, height: 18)
                if listening {
                    HStack(spacing: 1.5) {
                        ForEach(0..<3, id: \.self) { i in
                            let factor = [0.6, 1.0, 0.7][i]
                            Capsule().fill(.cyan).frame(width: 2, height: 3 + 10 * factor * voice.meter)
                        }
                    }
                    .animation(.linear(duration: 0.08), value: voice.meter)
                } else if busy {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                        .frame(width: 12, height: 12)
                } else {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6.5, height: 6.5)
                }
                Text(pillText)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(pillTextColor)
            }
            .padding(.leading, 8).padding(.vertical, 5)
            .overlay {
                CollapsedPillDragSurface(
                    onTap: { onExpand(true) },
                    onDragChange: onPillDragChange
                )
            }
            Button {
                if listening || busy || starting {
                    voice.cancel()
                } else {
                    voice.toggle(fromShortcut: true)
                }
            } label: {
                Image(systemName: buttonIcon)
                    .font(.system(size: busy ? 9.5 : 11.5, weight: .semibold))
                    .foregroundStyle(buttonTint)
                    .frame(width: 22, height: 22)
                    .background(buttonTint.opacity(overMic ? 0.30 : 0.16), in: Circle())
                    .overlay(Circle().strokeBorder(buttonTint.opacity(overMic ? 0.85 : 0.55), lineWidth: 0.9))
            }
            .buttonStyle(.plain)
            .onHover { over in
                overMic = over
                onMicHoverChange(over)
            }
            .padding(.trailing, 5)
            .help(busy ? "Working — click to stop" : (listening ? "Listening — click to mute microphone" : "Start listening"))
            .accessibilityLabel(busy ? "Working, click to stop" : (listening ? "Listening, click to mute" : "Start listening"))
            .accessibilityIdentifier("ANEMLL.hudCollapsedMic")
        }
        .frame(height: 32)
        .commandGlass(radius: 16)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1.0)
        )
        .accessibilityIdentifier("ANEMLL.hudCollapsedPill")
    }

    private var expandedContent: some View {
        VStack(spacing:6) {
            if listening || voice.phase == .requesting {
                listeningBadge
            } else if busy {
                resultBadge
            }
            if !busy || voice.voiceSession {
                editor.disabled(busy || voice.phase == .requesting)
            }
            if voice.previewOnly {
                Label("Preview · Desktop actions off",systemImage:"eye")
                    .font(.system(size:12,weight:.medium)).foregroundStyle(.yellow)
                    .padding(.horizontal,12).frame(height:24).commandGlass(radius:12)
                    .accessibilityIdentifier("ANEMLL.previewStatus")
            }
            if voice.guidedMode {
                HStack(spacing: 8) {
                    Label("Guided Mode is ON · Confirming every step", systemImage: "hand.raised.fill")
                        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(.orange)
                    Button("Turn Off") { voice.setGuidedMode(false) }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                    Button("Settings") { voice.openSettingsPopover?() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.cyan)
                }
                .padding(.horizontal, 12).frame(height: 26).commandGlass(radius: 13)
                .help("Guided Mode asks Yes/No before every step. Click Turn Off to run normal actions automatically, or Settings to configure.")
                .accessibilityIdentifier("ANEMLL.guidedStatus")
            }
            if voice.showQwenStrip {
                let connection = voice.qwenAvailability
                let callingQwen = voice.qwenCalling
                let lostConnection = voice.qwenTest && connection.unavailable
                let activeLabel = (voice.qwenActiveKind == "Qwen VL" || voice.qwenActiveKind == "API VL") ? "Vision…" : "Thinking…"
                let message = callingQwen ? activeLabel : (!voice.qwenTest ? "On-Device" : connection == .online ?
                    (voice.qwenStatus == "Ready" ? "Online" : voice.qwenStatus ?? "") : "Disconnected · \(connection.title)")
                HStack(spacing:7) {
                    if callingQwen {
                        Circle()
                            .fill(.green)
                            .frame(width:7,height:7)
                            .accessibilityIdentifier("ANEMLL.qwenActiveDot")
                    } else if lostConnection {
                        Circle()
                            .fill(.red)
                            .frame(width:7,height:7)
                            .accessibilityIdentifier("ANEMLL.qwenDisconnectedDot")
                    }
                    Menu {
                        Section("Planner Model") {
                            Toggle(voice.onDevicePlannerLabel, isOn: Binding(
                                get: { !voice.qwenTest },
                                set: { if $0 { voice.setQwenTest(false, userInitiated: true) } }
                            ))
                            .disabled(voice.qwenTest && !voice.canChangeServer)
                            ForEach(QwenAdvisor.Server.visibleCases, id: \.self) { server in
                                Toggle(voice.serverMenuLabel(server), isOn: Binding(
                                    get: { voice.qwenTest && voice.qwenServer == server },
                                    set: { if $0 { voice.activatePlannerServer(server) } }
                                ))
                                .disabled(!voice.canChangeServer)
                            }
                        }
                        Divider()
                        if ModelManager.shared.forgeSupervisor.hasBundledForgeApp {
                            if ModelManager.shared.forgeSupervisor.isLocalServerActive || ModelManager.shared.forgeSupervisor.isStarting {
                                Button("Stop Local Forge Server (:8081)") {
                                    ModelManager.shared.forgeSupervisor.stop(userRequested: true)
                                }
                            } else {
                                Button("Start Local Forge Server (:8081)") {
                                    ModelManager.shared.forgeSupervisor.startBundledForgeAppServer()
                                    voice.connectLocalForge()
                                }
                            }
                            Button("Open ANEMLL Forge App…") {
                                _ = ModelManager.shared.forgeSupervisor.openBundledForgeAppUI()
                            }
                            Divider()
                        }
                        Button("Configure Remote / URL API…") { voice.openCustomAPISettings?() }
                            .disabled(!voice.canChangeServer)
                        if !voice.canChangeServer { Text("Clear the field or wait for the current command to switch") }
                        Text(!voice.qwenTest
                             ? "Running fully on-device with Core AI Gemma E2B"
                             : voice.qwenServer == .m5
                             ? "Connects to local ANEMLL Forge on this Mac (127.0.0.1:8081)"
                             : voice.qwenServer == .custom
                             ? (voice.customAPIConfig.isConfigured
                                ? "Connects to \(voice.customAPIConfig.displayHost) (\(voice.customAPIConfig.model))"
                                : "Configure a remote Forge server or any OpenAI-compatible URL API")
                             : "Connects to \(voice.qwenServer.title)")
                    } label: {
                        Text(voice.qwenTest ? voice.qwenTitle : voice.onDevicePlannerLabel)
                            .fontWeight(.semibold)
                            .foregroundStyle(callingQwen ? .green : (lostConnection ? .red : .cyan))
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    .accessibilityIdentifier("ANEMLL.qwenServer")
                    Text(verbatim:message).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(callingQwen ? Color.green : (lostConnection ? Color.red : (!voice.qwenTest ? Color.green : Color.white)))
                        .accessibilityIdentifier("ANEMLL.qwenStatus")
                    Spacer(minLength:0)
                    Button(voice.qwenTest ? "Off" : "Enable") { voice.setQwenTest(!voice.qwenTest) }
                        .disabled(!voice.qwenTest && !voice.canChangeServer)
                        .buttonStyle(.plain).foregroundStyle(.white.opacity(0.85))
                        .accessibilityLabel(voice.qwenTest ? "Turn off Qwen test" : "Enable Qwen test")
                        .accessibilityIdentifier(voice.qwenTest ? "ANEMLL.qwenOff" : "ANEMLL.qwenOn")
                }
                .font(.system(size:11.5)).padding(.horizontal,12).frame(width:360,height:28)
                .commandGlass(radius:14)
                .overlay(
                    RoundedRectangle(cornerRadius:14,style:.continuous)
                        .strokeBorder(callingQwen ? Color.green.opacity(0.85) : (lostConnection ? Color.red.opacity(0.85) : Color.clear), lineWidth:1.25)
                )
                .background(
                    RoundedRectangle(cornerRadius:14,style:.continuous)
                        .fill(callingQwen ? Color.green.opacity(0.16) : (lostConnection ? Color.red.opacity(0.18) : Color.clear))
                )
                .animation(.easeInOut(duration:0.15), value:callingQwen)
                .animation(.easeInOut(duration:0.15), value:lostConnection)
                .help("\(voice.qwenTitle) · \(message). \(voice.qwenServer.title). " +
                      (voice.qwenTest ? "Off switches to limited offline mode." : "Enable to connect the planner for full multi-step control."))
            }
            if !voice.recentCommands.isEmpty && !busy && voice.phase != .requesting {
                recentHistorySection
            }
            if let choice = voice.tabChoice, !hasText, listening || voice.phase == .idle {
                choiceButton(choice)
            }
            if let id = voice.feedbackID, !hasText, listening || voice.phase == .idle {
                HStack(spacing:10) {
                    Text("Did you use this suggestion?")
                    Button("Yes") { voice.reportUse(id,used:true) }
                    Button("No") { voice.reportUse(id,used:false) }
                }
                .font(.system(size:12)).controlSize(.small).padding(.horizontal,12)
                .frame(height:30).commandGlass(radius:15)
            }
        }
        .overlay(alignment:.topLeading) {
            Button { voice.dismiss() } label: {
                Image(systemName:"xmark").font(.system(size:10,weight:.medium))
                    .frame(width:20,height:20)
                    .background(Color(white:0.31),in:Circle())
                    .overlay(Circle().strokeBorder(.white.opacity(0.23),lineWidth:0.75))
            }
            .buttonStyle(.plain).help("Close").accessibilityLabel("Close")
            .accessibilityIdentifier("ANEMLL.commandClose")
            .opacity(hovering ? 1 : 0).allowsHitTesting(hovering)
            .offset(x:-5,y:-5)
        }
    }

    private var recentHistorySection: some View {
        let latestNeedsAttention = voice.recentCommands.first.map { $0.status == "failed" || $0.status == "awaiting_clarification" || $0.status == "blocked" } ?? false
        let expanded = showHistory || voice.expandRecentHistory || latestNeedsAttention
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Button {
                    let next = !expanded
                    showHistory = next
                    voice.expandRecentHistory = next
                    if !next { expandedWhyID = nil }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                        Text("Recent (\(voice.recentCommands.count))")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.white.opacity(0.8))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("ANEMLL.historyToggle")
                Spacer(minLength: 0)
                if let latest = voice.recentCommands.first, latestNeedsAttention {
                    Text(latest.status == "failed" ? "Last failed" : (latest.status == "blocked" ? "Blocked" : "Needs input"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.orange)
                }
            }
            if expanded {
                ForEach(voice.recentCommands) { rec in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(statusColor(for: rec.status))
                                .frame(width: 6, height: 6)
                            Text(verbatim: rec.utterance)
                                .font(.system(size: 11.5))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .foregroundStyle(.white.opacity(0.92))
                            Spacer(minLength: 4)
                            Button(expandedWhyID == rec.id ? "Hide" : "Why") {
                                expandedWhyID = (expandedWhyID == rec.id) ? nil : rec.id
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.cyan)
                            .accessibilityIdentifier("ANEMLL.historyWhy.\(rec.id)")
                            Button("Edit") {
                                voice.editCommand(rec.utterance)
                                focused = true
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.yellow)
                            .disabled(busy || voice.phase == .requesting)
                            .help("Load into the Control computer box to edit before running")
                            .accessibilityIdentifier("ANEMLL.historyEdit.\(rec.id)")
                            Button("Retry") {
                                voice.retryTask(rec.id)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.green)
                            .disabled(busy || voice.phase == .requesting)
                            .accessibilityIdentifier("ANEMLL.historyRetry.\(rec.id)")
                        }
                        if expandedWhyID == rec.id {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: "Heard: “\(rec.utterance)” · \(rec.status)\(rec.retryCount > 0 ? " (retry \(rec.retryCount))" : "")")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.white.opacity(0.76))
                                    .fixedSize(horizontal: false, vertical: true)
                                if rec.steps.isEmpty {
                                    Text(verbatim: rec.summary.isEmpty ? "No steps executed." : rec.summary)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.white.opacity(0.68))
                                        .fixedSize(horizontal: false, vertical: true)
                                } else {
                                    ForEach(rec.steps) { st in
                                        HStack(alignment: .top, spacing: 5) {
                                            Text(st.status.rawValue)
                                                .font(.system(size: 9.5, weight: .semibold))
                                                .foregroundStyle(stepColor(for: st.status))
                                                .frame(minWidth: 68, alignment: .leading)
                                            Text(verbatim: "\(st.tool) — \(st.detail)")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(.white.opacity(0.8))
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                }
                                if let pend = rec.pending, !pend.isEmpty {
                                    Text(verbatim: "Pending: \(pend)")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.orange)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.leading, 12)
                            .padding(.top, 2)
                            .accessibilityIdentifier("ANEMLL.historyFacts.\(rec.id)")
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .frame(width: 360, alignment: .leading)
        .commandGlass(radius: 14)
        .accessibilityIdentifier("ANEMLL.recentHistory")
    }

    private func statusColor(for status: String) -> Color {
        switch status {
        case "completed": return .green
        case "failed", "awaiting_clarification", "blocked": return .orange
        default: return .blue
        }
    }

    private func stepColor(for status: VoiceAgentLoop.StepRecord.Status) -> Color {
        switch status {
        case .verified: return .green
        case .contradicted, .failed: return .orange
        default: return .cyan
        }
    }

    private func choiceButton(_ choice: VoiceControl.TabChoice) -> some View {
        Button { voice.chooseTab(choice.id) } label: {
            HStack(spacing: 7) {
                Image(systemName: choice.undo ? "arrow.uturn.backward" : "rectangle.on.rectangle")
                Text(choice.undo ? "Switch back" : "Switch tab").fontWeight(.semibold)
                Text(choice.title)
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(1).truncationMode(.middle)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 12).frame(maxWidth: 336, minHeight: 30)
            .commandGlass(radius: 15)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(choice.title)
        .accessibilityIdentifier("ANEMLL.switchTab")
    }

    private var editor: some View {
        VStack(alignment:.leading,spacing:3) {
            HStack(spacing:4) {
                PanelGrip().frame(width:22,height:26)
                TextField("",text:Binding(get:{voice.transcript},set:voice.edit),
                          prompt:Text("Control computer").foregroundColor(.white.opacity(0.75)))
                    .textFieldStyle(.plain).font(.system(size:13.5,weight:.medium))
                    .disableAutocorrection(true).focused($focused)
                    .accessibilityLabel("Command").accessibilityIdentifier("ANEMLL.commandInput")
                    .onSubmit { voice.submit() }
                    .onAppear { if voice.phase == .idle && shouldAutoFocus() { focused = true } }
                    .onChange(of: voice.focusInputRequest) { _, _ in focused = true }
                if !busy && voice.phase != .requesting {
                    if voice.showRunButton {
                        Button { voice.submit() } label: {
                            Image(systemName:"arrow.up.circle.fill")
                                .font(.system(size:21)).frame(width:26,height:26)
                        }
                        .buttonStyle(.plain).help("Run (Return)").accessibilityLabel("Run")
                        .accessibilityIdentifier("ANEMLL.commandRun")
                        .disabled(voice.transcript.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                    } else if !listening {
                        collapseHUDButton
                        Button { voice.toggle() } label: {
                            Image(systemName:"mic.slash.fill").font(.system(size:14,weight:.semibold))
                                .foregroundStyle(.red)
                                .frame(width:26,height:26)
                                .background(Color.red.opacity(overMic ? 0.28 : 0.16),in:Circle())
                                .overlay(Circle().strokeBorder(Color.red.opacity(overMic ? 0.85 : 0.55),lineWidth:1))
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain).onHover { overMic = $0 }
                        .help("Microphone muted — click to start listening")
                        .accessibilityLabel("Microphone muted, click to start listening")
                        .accessibilityIdentifier("ANEMLL.commandMic")
                    } else {
                        collapseHUDButton
                        Button {
                            voice.cancel()
                            if voice.autoCollapseHUD && voice.transcript.isEmpty {
                                onCollapse()
                            }
                        } label: {
                            Image(systemName:"mic.fill").font(.system(size:14,weight:.semibold))
                                .foregroundStyle(.green)
                                .frame(width:26,height:26)
                                .background(Color.green.opacity(overMic ? 0.28 : 0.16),in:Circle())
                                .overlay(Circle().strokeBorder(Color.green.opacity(overMic ? 0.85 : 0.55),lineWidth:1))
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain).onHover { overMic = $0 }
                        .help("Listening — click to mute microphone")
                        .accessibilityLabel("Listening, click to mute microphone")
                        .accessibilityIdentifier("ANEMLL.commandMic")
                    }
                }
            }
            .frame(height:26)
            if error || listening {
                Text(voice.status).font(.system(size:12))
                    .foregroundStyle(error ? Color.orange : Color.white.opacity(0.76))
                    .fixedSize(horizontal:false,vertical:true)
                    .padding(.bottom,6).padding(.trailing,8)
                    .accessibilityIdentifier("ANEMLL.commandStatus")
            }
        }
        .padding(.leading,8).padding(.trailing,6).padding(.vertical,5)
        .frame(width:error || listening || voice.qwenTest || voice.transcript.count > 24 ? 360 : 240)
        .commandGlass()
    }

    private var collapseHUDButton: some View {
        Button { onCollapse() } label: {
            Image(systemName: "chevron.up")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 24, height: 24)
                .background(Color.white.opacity(0.10), in: Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.20), lineWidth: 0.75))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Collapse HUD to compact pill")
        .accessibilityLabel("Collapse HUD")
        .accessibilityIdentifier("ANEMLL.hudCollapse")
    }

    private var listeningBadge: some View {
        VStack(spacing:-3) {
            Image(nsImage:NSApp.applicationIconImage)
                .resizable().interpolation(.high).frame(width:58,height:58)
                .accessibilityLabel("ANEMLL")
            HStack(spacing:6) {
                if listening {
                    HStack(spacing:1.6) {
                        ForEach(0..<5,id:\.self) { i in
                            let factor = [0.4,0.8,1.0,0.7,0.4][i]
                            Capsule().fill(.cyan).frame(width:2,height:3 + 13 * factor * voice.meter)
                        }
                    }
                    .animation(.linear(duration:0.08),value:voice.meter)
                    .accessibilityLabel("Microphone level")
                    .accessibilityValue("\(Int(voice.meter * 100)) percent")
                }
                Text(listening ? (voice.pushToTalkHolding ? "Hold \(voice.pushToTalkDisplay) · Release to run" : "Listening") : "Checking access…")
                    .font(.system(size:12,weight:.semibold))
                if voice.logTranscripts {
                    Image(systemName:"text.append")
                        .accessibilityLabel("Transcript logging on")
                        .help("Commands and replies are saved locally in CC.log. Turn this off in Voice settings.")
                }
                Button { voice.cancel() } label: {
                    Image(systemName:"stop.circle.fill").font(.system(size:17)).frame(width:22,height:22)
                }
                .buttonStyle(.plain).help(listening ? "Mute and discard the current command" : "Cancel")
                .accessibilityLabel(listening ? "Mute microphone" : "Cancel")
                .accessibilityIdentifier("ANEMLL.commandStop")
            }
            .padding(.leading,10).padding(.trailing,5).frame(height:29).commandGlass()
        }
    }

    private var resultBadge: some View {
        let callingQwen = voice.qwenCalling
        return HStack(spacing:7) {
            PanelGrip().frame(width:22,height:26)
            if callingQwen {
                Circle()
                    .fill(.green)
                    .frame(width:8,height:8)
            }
            ProgressView().controlSize(.small)
                .tint(callingQwen ? .green : .blue)
            Text(voice.status).font(.system(size:13,weight:.medium))
                .foregroundStyle(callingQwen ? Color.green : Color.white.opacity(0.94))
                .accessibilityIdentifier("ANEMLL.commandStatus")
            if let qwenKind = voice.qwenActiveKind {
                Text(qwenKind)
                    .font(.system(size:10.5,weight:.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal,6).padding(.vertical,2)
                    .background(Color.green, in:Capsule())
                    .accessibilityIdentifier("ANEMLL.qwenBusyBadge")
            }
        }
        .padding(.horizontal,15).frame(height:36).commandGlass()
        .overlay(
            RoundedRectangle(cornerRadius:20,style:.continuous)
                .strokeBorder(callingQwen ? Color.green.opacity(0.85) : Color.clear, lineWidth:1.25)
        )
        .background(
            RoundedRectangle(cornerRadius:20,style:.continuous)
                .fill(callingQwen ? Color.green.opacity(0.14) : Color.clear)
        )
        .animation(.easeInOut(duration:0.15), value:callingQwen)
    }
}

// Keep a short confirmation readable. Longer replies get two seconds to
// notice them and another second per three words. Hover stops the clock.
struct ReplyLifetime {
    private(set) var remaining: TimeInterval
    init(_ text: String) {
        let count = text.split(whereSeparator:{ $0.isWhitespace }).count
        remaining = max(4,2 + Double(count) / 3)
    }
    mutating func advance(_ seconds: TimeInterval, hovering: Bool) {
        if !hovering { remaining = max(0,remaining - seconds) }
    }
}

private final class BubbleBackground: NSView {
    var light = false
    var onDragStart: (() -> Void)?
    var onDrag: ((NSPoint, NSPoint) -> Void)?
    var onDragEnd: (() -> Void)?
    var onReset: (() -> Void)?
    private var dragOffset: NSPoint?
    private var moved = false
    private(set) var isDragging = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Let buttons handle clicks normally, while dragging anywhere else on the bubble
    // (including over the text label) moves the bubble smoothly.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        var cur: NSView? = hit
        while let v = cur, v !== self {
            if v is NSButton { return v }
            cur = v.superview
        }
        return self
    }

    override func draw(_ dirtyRect: NSRect) {
        (light ? NSColor.white : .black).withAlphaComponent(0.97).setFill()
        let capsule = NSBezierPath(roundedRect:bounds.insetBy(dx:0.5,dy:0.5),xRadius:21,yRadius:21)
        capsule.fill()
        (light ? NSColor.black : .white).withAlphaComponent(0.4).setStroke()
        capsule.stroke()
        // Subtle 6-dot drag grip on the left edge so users know the bubble is movable.
        (light ? NSColor.black : .white).withAlphaComponent(0.36).setFill()
        let gripCenterX: CGFloat = 12.5
        let gripCenterY: CGFloat = bounds.midY
        for dx in [-2.1, 2.1] as [CGFloat] {
            for dy in [-4.5, 0.0, 4.5] as [CGFloat] {
                NSBezierPath(ovalIn: NSRect(x: gripCenterX + dx - 1.1, y: gripCenterY + dy - 1.1, width: 2.2, height: 2.2)).fill()
            }
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        if event.clickCount == 2 {
            dragOffset = nil
            moved = false
            isDragging = false
            onReset?()
            return
        }
        let screenPoint = window.convertPoint(toScreen: event.locationInWindow)
        dragOffset = NSPoint(x: window.frame.origin.x - screenPoint.x,
                             y: window.frame.origin.y - screenPoint.y)
        moved = false
        isDragging = true
        onDragStart?()
        NSCursor.closedHand.push()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let offset = dragOffset else { return }
        let screenPoint = window.convertPoint(toScreen: event.locationInWindow)
        let origin = NSPoint(x: screenPoint.x + offset.x, y: screenPoint.y + offset.y)
        moved = true
        onDrag?(origin, screenPoint)
    }

    override func mouseUp(with event: NSEvent) {
        if dragOffset != nil { NSCursor.pop() }
        isDragging = false
        if moved { onDragEnd?() }
        dragOffset = nil
        moved = false
    }
}

private final class BubbleCloseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
}

@MainActor
final class ReplyBubble: NSPanel {
    enum Phase: Equatable {
        case listening
        case processing
        case reply
        case confirmation
        case autoScroll
    }

    struct GuidedNotice {
        let onTurnOff: () -> Void
        let onOpenSettings: () -> Void
    }

    struct ConfirmActions {
        let primaryTitle: String
        let secondaryTitle: String?
        let cancelTitle: String
        let listeningText: String?
        let primaryIsGreen: Bool
        let cancelIsRed: Bool
        let onPrimary: () -> Void
        let onSecondary: (() -> Void)?
        let onCancel: () -> Void
    }

    private struct ConfirmKey: Equatable {
        let primaryTitle: String
        let secondaryTitle: String?
        let cancelTitle: String
        let listeningText: String?
        let primaryIsGreen: Bool
        let cancelIsRed: Bool

        init(_ actions: ConfirmActions) {
            primaryTitle = actions.primaryTitle
            secondaryTitle = actions.secondaryTitle
            cancelTitle = actions.cancelTitle
            listeningText = actions.listeningText
            primaryIsGreen = actions.primaryIsGreen
            cancelIsRed = actions.cancelIsRed
        }
    }

    private struct DisplayKey: Equatable {
        let text: String
        let phase: Phase
        let turnID: UUID
        let light: Bool
        let hasGuidedNotice: Bool
        let confirmKey: ConfirmKey?
        let screenID: Int?
    }

    private var timer: Task<Void, Never>?
    private var presentationRevision: UInt64 = 0
    private var activeGuidedNotice: GuidedNotice?
    private var activeConfirmActions: ConfirmActions?
    private weak var guidedLabel: NSTextField?
    private weak var guidedTurnOffButton: NSButton?
    private let preferences: UserDefaults
    var onVisibilityChange: ((Bool) -> Void)?
    private static let placementKey = "ReplyBubblePlacement"

    // Persistent view hierarchy retained across updates to avoid flicker / nil-view frames.
    private let backgroundView: BubbleBackground
    private let label: NSTextField
    private let leadingIconView: NSImageView
    private let spinnerView: NSProgressIndicator
    private let closeButton: BubbleCloseButton
    private let footerContainer: NSView

    private var lastDisplayKey: DisplayKey?
    private var activeScreenRef: NSScreen?
    private var peakTurnID: UUID?
    private var peakTextWidth: CGFloat = 0
    private var peakTextHeight: CGFloat = 0

    // Diagnostics for AppKit regression tests (counts real window ordering / content swaps).
    private(set) var orderFrontCount = 0
    private(set) var orderOutCount = 0
    private(set) var nilContentViewCount = 0
    private(set) var layoutUpdateCount = 0
    private(set) var announcementCount = 0
    var textLabel: NSTextField { label }

    func resetDiagnostics() {
        orderFrontCount = 0
        orderOutCount = 0
        nilContentViewCount = 0
        layoutUpdateCount = 0
        announcementCount = 0
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override var contentView: NSView? {
        didSet {
            if contentView == nil { nilContentViewCount += 1 }
        }
    }

    override func orderFrontRegardless() {
        orderFrontCount += 1
        super.orderFrontRegardless()
    }

    override func orderOut(_ sender: Any?) {
        orderOutCount += 1
        super.orderOut(sender)
    }

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        self.backgroundView = BubbleBackground(frame: .zero)
        self.label = NSTextField(wrappingLabelWithString: "")
        self.leadingIconView = NSImageView(frame: .zero)
        self.spinnerView = NSProgressIndicator(frame: .zero)
        self.closeButton = BubbleCloseButton(frame: .zero)
        self.footerContainer = NSView(frame: .zero)

        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        identifier = NSUserInterfaceItemIdentifier("ANEMLL.reply")
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        ignoresMouseEvents = false
        isMovableByWindowBackground = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        // Keep visible to macOS Screen Sharing & screen recordings on macOS 15+;
        // ScreenCaptureBackend already excludes our PID via SCContentFilter.
        if #unavailable(macOS 15) { sharingType = .none }

        backgroundView.toolTip = "Drag anywhere to move · Double-click to reset position"

        // Keep label as subviews[0] for stable identity and test compatibility.
        label.font = .systemFont(ofSize: 19, weight: .medium)
        label.alignment = .center
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.setAccessibilityIdentifier("ANEMLL.replyText")
        backgroundView.addSubview(label)

        leadingIconView.imageScaling = .scaleProportionallyDown
        leadingIconView.isHidden = true
        leadingIconView.setAccessibilityIdentifier("ANEMLL.replyIcon")
        backgroundView.addSubview(leadingIconView)

        spinnerView.style = .spinning
        spinnerView.controlSize = .small
        spinnerView.isDisplayedWhenStopped = false
        spinnerView.isHidden = true
        spinnerView.setAccessibilityIdentifier("ANEMLL.replySpinner")
        backgroundView.addSubview(spinnerView)

        closeButton.isBordered = false
        closeButton.bezelStyle = .inline
        closeButton.wantsLayer = true
        closeButton.layer?.cornerRadius = 11
        closeButton.toolTip = "Close (or double-click bubble to reset position)"
        closeButton.setAccessibilityIdentifier("ANEMLL.replyClose")
        closeButton.setAccessibilityLabel("Close reply")
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        if let sym = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .bold)) {
            closeButton.image = sym
        } else {
            closeButton.title = "×"
        }
        backgroundView.addSubview(closeButton)

        backgroundView.addSubview(footerContainer)

        backgroundView.onDrag = { [weak self] origin, pointer in
            guard let self else { return }
            let fallback = self.screen ?? self.activeScreenRef ?? NSScreen.main
            guard let targetScreen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? fallback else { return }
            self.setFrame(self.clampedFrame(origin: origin, size: self.frame.size, on: targetScreen), display: true)
        }
        backgroundView.onDragEnd = { [weak self] in
            self?.savePlacement()
        }
        backgroundView.onReset = { [weak self] in
            guard let self else { return }
            self.preferences.removeObject(forKey: Self.placementKey)
            guard let resetScreen = self.screen ?? self.activeScreenRef ?? NSScreen.main else { return }
            self.setFrame(self.targetFrame(size: self.frame.size, on: resetScreen), display: true)
        }

        contentView = backgroundView
    }

    func hide() {
        presentationRevision &+= 1
        timer?.cancel()
        timer = nil
        activeGuidedNotice = nil
        activeConfirmActions = nil
        guidedLabel = nil
        guidedTurnOffButton = nil
        lastDisplayKey = nil
        peakTurnID = nil
        peakTextWidth = 0
        peakTextHeight = 0
        spinnerView.stopAnimation(nil)
        spinnerView.isHidden = true
        leadingIconView.isHidden = true
        clearFooter()
        if isVisible {
            orderOut(nil)
            onVisibilityChange?(false)
        }
    }

    private func clearFooter() {
        for sub in footerContainer.subviews { sub.removeFromSuperview() }
        guidedLabel = nil
        guidedTurnOffButton = nil
    }

    private func clampedFrame(origin: NSPoint, size: NSSize, on screen: NSScreen) -> NSRect {
        let area = screen.visibleFrame
        return NSRect(
            x: max(area.minX, min(round(origin.x), area.maxX - size.width)),
            y: max(area.minY, min(round(origin.y), area.maxY - size.height)),
            width: size.width,
            height: size.height
        )
    }

    private func displayID(_ screen: NSScreen) -> Int? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.intValue
    }

    private func targetFrame(size: NSSize, on screen: NSScreen) -> NSRect {
        if let saved = preferences.dictionary(forKey: Self.placementKey),
           let rx = saved["rx"] as? Double, let ry = saved["ry"] as? Double {
            let savedDisplay = saved["display"] as? Int
            let chosenScreen = (savedDisplay.flatMap { id in
                NSScreen.screens.first { displayID($0) == id }
            }) ?? screen
            let area = chosenScreen.visibleFrame
            let x = area.minX + rx * area.width - size.width / 2
            let y = area.minY + ry * area.height - size.height / 2
            return clampedFrame(origin: NSPoint(x: x, y: y), size: size, on: chosenScreen)
        }
        let area = screen.visibleFrame
        return NSRect(x: round(area.midX - size.width / 2), y: area.minY + 54,
                      width: size.width, height: size.height)
    }

    private func savePlacement() {
        guard let currentScreen = screen ?? activeScreenRef ?? NSScreen.main else { return }
        let area = currentScreen.visibleFrame
        guard area.width > 1, area.height > 1 else { return }
        let rx = Double((frame.midX - area.minX) / area.width)
        let ry = Double((frame.midY - area.minY) / area.height)
        var payload: [String: Any] = ["rx": min(1, max(0, rx)), "ry": min(1, max(0, ry))]
        if let id = displayID(currentScreen) { payload["display"] = id }
        preferences.set(payload, forKey: Self.placementKey)
    }

    @objc private func closeClicked() {
        if let onCancel = activeConfirmActions?.onCancel {
            onCancel()
        } else {
            hide()
        }
    }

    @objc private func confirmPrimaryClicked() {
        activeConfirmActions?.onPrimary()
    }

    @objc private func confirmSecondaryClicked() {
        activeConfirmActions?.onSecondary?()
    }

    @objc private func confirmCancelClicked() {
        activeConfirmActions?.onCancel()
    }

    @objc private func guidedTurnOffClicked() {
        activeGuidedNotice?.onTurnOff()
        guidedLabel?.stringValue = "Guided Mode turned OFF — future steps won't ask."
        guidedTurnOffButton?.isHidden = true
    }

    @objc private func guidedSettingsClicked() {
        activeGuidedNotice?.onOpenSettings()
    }

    /// Keeps the floating reply bubble concise (never expanding into a screen-blocking wall of
    /// raw tool/vision text). Full details remain in Recent → Why.
    static func summarizeForBubble(_ raw: String, maxChars: Int = 320) -> String {
        let collapsed = raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > maxChars else { return collapsed }
        let suffix = "… (see Why)"
        let budget = max(80, maxChars - suffix.count)
        let prefix = String(collapsed.prefix(budget))
        if let sentEnd = prefix.range(of: #"[.!?](?:\s|$)"#, options: [.regularExpression, .backwards]),
           prefix.distance(from: prefix.startIndex, to: sentEnd.lowerBound) >= budget / 2 {
            return String(prefix[..<sentEnd.upperBound]).trimmingCharacters(in: .whitespaces) + " (see Why)"
        }
        if let space = prefix.lastIndex(of: " "),
           prefix.distance(from: prefix.startIndex, to: space) >= budget / 2 {
            return String(prefix[..<space]).trimmingCharacters(in: .whitespacesAndNewlines) + suffix
        }
        return prefix.trimmingCharacters(in: .whitespacesAndNewlines) + suffix
    }

    func show(_ text: String, on screen: NSScreen?, phase: Phase = .reply, turnID: UUID = UUID(),
              untilAnswered: Bool = false, guidedNotice: GuidedNotice? = nil, confirmActions: ConfirmActions? = nil) {
        guard let activeScreen = screen ?? self.screen ?? NSScreen.main else { return }
        activeScreenRef = activeScreen
        let displayText = (phase == .reply) ? Self.summarizeForBubble(text) : text

        // Cancel any prior expiry timer and advance revision so stale tasks can never dismiss this presentation.
        presentationRevision &+= 1
        let revision = presentationRevision
        timer?.cancel()
        timer = nil

        // Always rebind action closures synchronously (clears obsolete handlers even if text matches).
        activeGuidedNotice = guidedNotice
        activeConfirmActions = confirmActions

        let isLight = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let nextKey = DisplayKey(
            text: displayText,
            phase: phase,
            turnID: turnID,
            light: isLight,
            hasGuidedNotice: guidedNotice != nil,
            confirmKey: confirmActions.map(ConfirmKey.init),
            screenID: displayID(activeScreen)
        )

        let needsVisualUpdate = !isVisible || lastDisplayKey != nextKey
        let shouldAnnounce = needsVisualUpdate && (phase == .reply || phase == .confirmation)

        if needsVisualUpdate {
            let previousPhase = lastDisplayKey?.phase
            let previousLight = lastDisplayKey?.light
            let previousConfirm = lastDisplayKey?.confirmKey
            let previousGuided = lastDisplayKey?.hasGuidedNotice
            lastDisplayKey = nextKey
            layoutUpdateCount += 1

            if contentView !== backgroundView {
                contentView = backgroundView
            }

            let hasLeading = (phase == .listening || phase == .processing)
            let leadingSpace: CGFloat = hasLeading ? 26 : 0
            let leftPad: CGFloat = 24
            let rightPad: CGFloat = 34
            let region = activeScreen.visibleFrame
            let maxTextWidth = max(120, min(600, region.width - 96 - leadingSpace))

            label.stringValue = displayText
            label.alignment = hasLeading ? .left : .center
            label.preferredMaxLayoutWidth = maxTextWidth
            let measured = label.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: maxTextWidth, height: 10000))
            let rawTextW = min(maxTextWidth, ceil(measured.width) + 4)
            let rawTextH = max(24, ceil(measured.height))

            let textW: CGFloat
            let textH: CGFloat
            switch phase {
            case .listening:
                if peakTurnID != turnID {
                    peakTurnID = turnID
                    peakTextWidth = 0
                    peakTextHeight = 0
                }
                peakTextWidth = max(peakTextWidth, rawTextW)
                peakTextHeight = max(peakTextHeight, rawTextH)
                textW = peakTextWidth
                textH = peakTextHeight
            case .processing:
                if peakTurnID == turnID {
                    peakTextWidth = max(peakTextWidth, rawTextW)
                    peakTextHeight = max(peakTextHeight, rawTextH)
                } else {
                    peakTurnID = turnID
                    peakTextWidth = rawTextW
                    peakTextHeight = rawTextH
                }
                textW = peakTextWidth
                textH = peakTextHeight
            case .reply, .confirmation, .autoScroll:
                peakTurnID = nil
                peakTextWidth = 0
                peakTextHeight = 0
                textW = rawTextW
                textH = rawTextH
            }

            let confirmHeight: CGFloat = confirmActions != nil ? 36 : 0
            let guidedHeight: CGFloat = guidedNotice != nil ? 28 : 0
            let footerHeight: CGFloat = confirmHeight + guidedHeight
            let minContentWidth: CGFloat = guidedNotice != nil ? 410 : (confirmActions != nil ? 360 : 0)
            let contentW = max(minContentWidth, textW + leadingSpace)
            let bubbleSize = NSSize(width: contentW + leftPad + rightPad, height: textH + 18 + footerHeight)

            // Update appearance and indicator state in place.
            if backgroundView.light != isLight {
                backgroundView.light = isLight
            }
            label.textColor = isLight ? .black : .white
            closeButton.contentTintColor = (isLight ? NSColor.black : NSColor.white).withAlphaComponent(0.75)
            closeButton.layer?.backgroundColor = (isLight ? NSColor.black : NSColor.white).withAlphaComponent(0.12).cgColor

            if phase == .listening {
                spinnerView.stopAnimation(nil)
                spinnerView.isHidden = true
                if previousPhase != .listening || previousLight != isLight || leadingIconView.image == nil {
                    let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
                        .applying(NSImage.SymbolConfiguration(paletteColors: [.systemRed]))
                    let mic = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Listening")?
                        .withSymbolConfiguration(config)
                    mic?.isTemplate = false
                    leadingIconView.image = mic
                }
                leadingIconView.isHidden = false
                leadingIconView.frame = NSRect(
                    x: leftPad,
                    y: 9 + footerHeight + round((textH - 18) / 2),
                    width: 18,
                    height: 18
                )
            } else if phase == .processing {
                leadingIconView.isHidden = true
                spinnerView.appearance = NSAppearance(named: isLight ? .aqua : .darkAqua)
                spinnerView.frame = NSRect(
                    x: leftPad,
                    y: 9 + footerHeight + round((textH - 16) / 2),
                    width: 16,
                    height: 16
                )
                spinnerView.isHidden = false
                spinnerView.startAnimation(nil)
            } else {
                leadingIconView.isHidden = true
                spinnerView.stopAnimation(nil)
                spinnerView.isHidden = true
            }

            let labelX = leftPad + leadingSpace
            let labelW = contentW - leadingSpace
            label.frame = NSRect(x: labelX, y: 9 + footerHeight, width: labelW, height: textH)

            let closeSize: CGFloat = 22
            closeButton.frame = NSRect(
                x: bubbleSize.width - closeSize - 8,
                y: bubbleSize.height - closeSize - 7,
                width: closeSize,
                height: closeSize
            )

            let footerChanged = previousConfirm != nextKey.confirmKey ||
                previousGuided != nextKey.hasGuidedNotice ||
                previousLight != isLight ||
                footerContainer.frame.size != NSSize(width: bubbleSize.width, height: footerHeight)
            footerContainer.frame = NSRect(x: 0, y: 0, width: bubbleSize.width, height: footerHeight)
            if footerHeight == 0 {
                clearFooter()
            } else if footerChanged {
                rebuildFooter(
                    bubbleWidth: bubbleSize.width,
                    guidedHeight: guidedHeight,
                    isLight: isLight,
                    confirmActions: confirmActions,
                    guidedNotice: guidedNotice
                )
            }

            let destinationFrame: NSRect
            if backgroundView.isDragging {
                let dragScreen = self.screen ?? activeScreen
                destinationFrame = clampedFrame(origin: frame.origin, size: bubbleSize, on: dragScreen)
            } else {
                destinationFrame = targetFrame(size: bubbleSize, on: activeScreen)
            }

            backgroundView.frame = NSRect(origin: .zero, size: bubbleSize)
            if frame != destinationFrame {
                setFrame(destinationFrame, display: true)
            }
            backgroundView.needsDisplay = true

            if !isVisible {
                orderFrontRegardless()
                onVisibilityChange?(true)
            }
            invalidateShadow()
        }

        if shouldAnnounce {
            announcementCount += 1
            NSAccessibility.post(element: label, notification: .announcementRequested, userInfo: [
                .announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ])
        }

        // Separate expiry from rendering: only finished replies auto-dismiss via ReplyLifetime.
        guard phase == .reply && !untilAnswered else { return }
        timer = Task { [weak self] in
            var lifetime = ReplyLifetime(text)
            while lifetime.remaining > 0 {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
                guard let self, self.presentationRevision == revision else { return }
                let hoveringOrDragging = self.backgroundView.isDragging || self.frame.contains(NSEvent.mouseLocation)
                lifetime.advance(0.1, hovering: hoveringOrDragging)
            }
            guard let self, self.presentationRevision == revision else { return }
            self.hide()
        }
    }

    private func rebuildFooter(
        bubbleWidth: CGFloat,
        guidedHeight: CGFloat,
        isLight: Bool,
        confirmActions: ConfirmActions?,
        guidedNotice: GuidedNotice?
    ) {
        clearFooter()
        let fg: NSColor = isLight ? .black : .white

        if let confirmActions {
            let rowY: CGFloat = 8 + guidedHeight
            let btnHeight: CGFloat = 26
            let gap: CGFloat = 8
            let primaryBG = confirmActions.primaryIsGreen
                ? NSColor.systemGreen.withAlphaComponent(isLight ? 0.88 : 0.85)
                : fg.withAlphaComponent(isLight ? 0.14 : 0.20)
            let primaryText: NSColor = confirmActions.primaryIsGreen ? .white : fg
            let cancelBG = confirmActions.cancelIsRed
                ? NSColor.systemRed.withAlphaComponent(isLight ? 0.88 : 0.85)
                : fg.withAlphaComponent(isLight ? 0.14 : 0.20)
            let cancelText: NSColor = confirmActions.cancelIsRed ? .white : fg
            var buttons: [(title: String, width: CGFloat, bg: NSColor, textColor: NSColor, id: String, action: Selector)] = [
                (confirmActions.primaryTitle, 72, primaryBG, primaryText, "ANEMLL.replyYes", #selector(confirmPrimaryClicked)),
            ]
            if let second = confirmActions.secondaryTitle {
                buttons.append((second, 72, NSColor.systemBlue.withAlphaComponent(isLight ? 0.85 : 0.80), .white, "ANEMLL.replySecond", #selector(confirmSecondaryClicked)))
            }
            buttons.append((confirmActions.cancelTitle, 72, cancelBG, cancelText, "ANEMLL.replyNo", #selector(confirmCancelClicked)))

            let totalButtonsWidth = buttons.reduce(CGFloat(0)) { $0 + $1.width } + gap * CGFloat(buttons.count - 1)
            let micText = confirmActions.listeningText ?? ""
            let micWidth: CGFloat = micText.isEmpty ? 0 : 104
            let groupWidth = totalButtonsWidth + (micWidth > 0 ? micWidth + 10 : 0)
            var x = max(24, round((bubbleWidth - groupWidth) / 2))

            for item in buttons {
                let btn = BubbleCloseButton(frame: NSRect(x: x, y: rowY, width: item.width, height: btnHeight))
                btn.isBordered = false
                btn.wantsLayer = true
                btn.layer?.cornerRadius = 13
                btn.layer?.backgroundColor = item.bg.cgColor
                btn.attributedTitle = NSAttributedString(
                    string: item.title,
                    attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: item.textColor]
                )
                btn.setAccessibilityIdentifier(item.id)
                btn.setAccessibilityLabel(item.title)
                btn.target = self
                btn.action = item.action
                footerContainer.addSubview(btn)
                x += item.width + gap
            }

            if !micText.isEmpty {
                let micLabel = NSTextField(labelWithString: micText)
                micLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
                micLabel.textColor = (isLight ? NSColor.systemGreen.blended(withFraction: 0.35, of: .black) : NSColor.systemGreen) ?? .systemGreen
                micLabel.frame = NSRect(x: x + 2, y: rowY + 4, width: micWidth, height: 18)
                micLabel.setAccessibilityIdentifier("ANEMLL.replyListeningNote")
                footerContainer.addSubview(micLabel)
            }
        }

        if guidedNotice != nil {
            let noticeLabel = NSTextField(labelWithString: "Guided Mode is ON (asking every step)")
            noticeLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
            noticeLabel.textColor = isLight ? NSColor.systemOrange.blended(withFraction: 0.35, of: .black) ?? .systemOrange : .systemOrange
            noticeLabel.frame = NSRect(x: 18, y: 8, width: bubbleWidth - 178, height: 18)
            noticeLabel.setAccessibilityIdentifier("ANEMLL.replyGuidedNote")
            footerContainer.addSubview(noticeLabel)
            self.guidedLabel = noticeLabel

            let turnOffBtn = BubbleCloseButton(frame: NSRect(x: bubbleWidth - 156, y: 6, width: 68, height: 21))
            turnOffBtn.title = "Turn Off"
            turnOffBtn.font = .systemFont(ofSize: 11, weight: .semibold)
            turnOffBtn.isBordered = false
            turnOffBtn.wantsLayer = true
            turnOffBtn.layer?.cornerRadius = 10
            turnOffBtn.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(isLight ? 0.22 : 0.32).cgColor
            turnOffBtn.contentTintColor = fg
            turnOffBtn.attributedTitle = NSAttributedString(
                string: "Turn Off",
                attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: fg]
            )
            turnOffBtn.toolTip = "Turn off Guided Mode so normal actions run without asking every step"
            turnOffBtn.setAccessibilityIdentifier("ANEMLL.replyGuidedOff")
            turnOffBtn.target = self
            turnOffBtn.action = #selector(guidedTurnOffClicked)
            footerContainer.addSubview(turnOffBtn)
            self.guidedTurnOffButton = turnOffBtn

            let settingsBtn = BubbleCloseButton(frame: NSRect(x: bubbleWidth - 82, y: 6, width: 66, height: 21))
            settingsBtn.title = "Settings"
            settingsBtn.isBordered = false
            settingsBtn.wantsLayer = true
            settingsBtn.layer?.cornerRadius = 10
            settingsBtn.layer?.backgroundColor = fg.withAlphaComponent(0.12).cgColor
            settingsBtn.attributedTitle = NSAttributedString(
                string: "Settings",
                attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: fg]
            )
            settingsBtn.toolTip = "Open Agent Host settings (Settings ▾ → Guided step-by-step)"
            settingsBtn.setAccessibilityIdentifier("ANEMLL.replyGuidedSettings")
            settingsBtn.target = self
            settingsBtn.action = #selector(guidedSettingsClicked)
            footerContainer.addSubview(settingsBtn)
        }
    }
}

/// Native macOS configuration window for any OpenAI-compatible URL API endpoint
/// (OpenAI, Gemini OpenAI-compat, OpenRouter, Ollama, LM Studio, vLLM, or LAN Forge).
@MainActor
final class CustomAPISettingsWindow: NSWindow {
    init(voice: VoiceControl) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        title = "Configure Model URL API"
        isReleasedWhenClosed = false
        level = .floating
        center()
        let host = NSHostingController(rootView: CustomAPISettingsView(voice: voice, onClose: { [weak self] in
            self?.close()
        }))
        contentViewController = host
    }

    func present() {
        center()
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }
}

private struct CustomAPISettingsView: View {
    @ObservedObject var voice: VoiceControl
    let onClose: () -> Void

    @State private var baseURL = ""
    @State private var model = ""
    @State private var apiKey = ""
    @State private var useForVision = true
    @State private var testing = false
    @State private var feedback: String? = nil
    @State private var feedbackIsError = false

    private struct Preset {
        let name: String
        let url: String
        let model: String
    }

    private let presets: [Preset] = [
        .init(name: "OpenAI", url: "https://api.openai.com/v1", model: "gpt-4.1-mini"),
        .init(name: "Google Gemini (OpenAI-compat)", url: "https://generativelanguage.googleapis.com/v1beta/openai", model: "gemini-2.5-flash"),
        .init(name: "OpenRouter", url: "https://openrouter.ai/api/v1", model: "qwen/qwen3.5-35b-a3b"),
        .init(name: "Ollama (Local)", url: "http://127.0.0.1:11434/v1", model: "qwen3.5:35b"),
        .init(name: "LM Studio (Local)", url: "http://127.0.0.1:1234/v1", model: "local-model"),
        .init(name: "ANEMLL Forge (Local)", url: "http://127.0.0.1:8081/v1", model: "qwen4-35b-a3b"),
        .init(name: "ANEMLL Forge (Remote LAN)", url: "http://mac-studio.local:8081/v1", model: "qwen4-35b-a3b"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("OpenAI-Compatible Chat Completions API")
                    .font(.headline)
                Spacer()
                Menu("Presets") {
                    ForEach(presets, id: \.name) { preset in
                        Button(preset.name) {
                            baseURL = preset.url
                            model = preset.model
                            feedback = nil
                        }
                    }
                }
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Base URL (e.g. https://api.openai.com/v1)").font(.caption).foregroundStyle(.secondary)
                TextField("https://api.openai.com/v1", text: $baseURL)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Model ID").font(.caption).foregroundStyle(.secondary)
                TextField("gpt-4.1-mini", text: $model)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("API Key (optional for local servers; stored in Keychain)")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if voice.hasCustomAPIKey {
                        Button("Clear Key") {
                            voice.clearCustomAPIKey()
                            apiKey = ""
                            feedback = "Cleared saved Keychain API key."
                            feedbackIsError = false
                        }
                        .buttonStyle(.link).font(.caption)
                    }
                }
                SecureField(voice.hasCustomAPIKey ? "Saved in Keychain (leave blank to keep)" : "sk-… (optional)", text: $apiKey)
                    .textFieldStyle(.roundedBorder)
            }

            Toggle("Allow this API as remote Vision fallback (local Gemma 4 E2B still runs first)", isOn: $useForVision)
                .font(.caption)

            if let feedback {
                Text(feedback)
                    .font(.caption)
                    .foregroundStyle(feedbackIsError ? Color.red : Color.green)
                    .lineLimit(2)
            }

            Spacer(minLength: 4)

            HStack {
                Button(testing ? "Testing…" : "Test Connection") {
                    testing = true
                    feedback = nil
                    Task {
                        let status = await voice.testCustomAPI(
                            baseURL: baseURL,
                            model: model,
                            apiKey: apiKey,
                            keepExistingKey: true
                        )
                        testing = false
                        feedback = status.title
                        feedbackIsError = status.unavailable
                    }
                }
                .disabled(testing || baseURL.trimmingCharacters(in: .whitespaces).isEmpty || model.trimmingCharacters(in: .whitespaces).isEmpty)

                Spacer()

                Button("Cancel") { onClose() }
                    .keyboardShortcut(.cancelAction)

                Button("Save & Use") {
                    if let err = voice.configureCustomAPI(
                        baseURL: baseURL,
                        model: model,
                        apiKey: apiKey,
                        keepExistingKey: true,
                        useForVision: useForVision,
                        activate: true
                    ) {
                        feedback = err
                        feedbackIsError = true
                    } else {
                        onClose()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 460)
        .onAppear {
            baseURL = voice.customAPIConfig.baseURL
            model = voice.customAPIConfig.model
            useForVision = voice.customAPIConfig.useForVision
            apiKey = ""
        }
    }
}

#if !COMMAND_PANEL_TESTS
final class ModelManagerWindow: NSWindow {
    init(host: HostViewModel, voice: VoiceControl, manager: ModelManager = .shared) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 660, height: 650),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        title = "ANEMLL Setup & Models"
        isReleasedWhenClosed = false
        // Must remain at .normal level (not .floating) so macOS 27's System & App Protection
        // Override sheet never triggers anti-clickjacking input suppression.
        level = .normal
        center()
        contentViewController = NSHostingController(
            rootView: OnboardingAndModelsView(host: host, voice: voice, manager: manager, onClose: { [weak self] in
                self?.close()
            })
        )
    }

    func present() {
        ModelManager.shared.refreshStatuses()
        center()
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }
}

private struct OnboardingAndModelsView: View {
    @ObservedObject var host: HostViewModel
    @ObservedObject var voice: VoiceControl
    @ObservedObject var manager: ModelManager
    @ObservedObject var forge: ManagedForgeSupervisor
    @ObservedObject private var coreAIWarmup = CoreAIWarmupMonitor.shared
    @ObservedObject private var updater = AppUpdater.shared
    let onClose: () -> Void

    @State private var step = 0 // 0=Permissions, 1=Core AI Pack, 2=Qwen 35B Planner, 3=Ready
    @State private var micAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var manifestInput = ""
    @State private var loadingManifest = false
    @State private var forgeTestResult: String? = nil
    @State private var forgeTestOK = false
    @State private var testingForge = false

    private let stepTitles = ["1. Permissions", "2. Core AI Pack", "3. Planner (LLM)", "4. Ready"]
    private let pollTimer = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()

    init(host: HostViewModel, voice: VoiceControl, manager: ModelManager, onClose: @escaping () -> Void) {
        self.host = host
        self.voice = voice
        self.manager = manager
        self.forge = manager.forgeSupervisor
        self.onClose = onClose
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header + Mac hardware detection banner
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text("ANEMLL Computer Control Setup")
                        .font(.title3.weight(.semibold))
                    Spacer()
                    Button("Refresh") {
                        refreshAll()
                    }
                    .controlSize(.small)
                }
                Text(manager.hardware.summaryLine)
                    .font(.caption)
                    .foregroundColor(.secondary)

                // Stepper tabs
                HStack(spacing: 6) {
                    ForEach(0..<stepTitles.count, id: \.self) { idx in
                        Button {
                            step = idx
                        } label: {
                            Text(stepTitles[idx])
                                .font(.caption.weight(step == idx ? .semibold : .regular))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .frame(maxWidth: .infinity)
                                .background(step == idx ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08))
                                .cornerRadius(6)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 4)
            }
            .padding(16)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch step {
                    case 0: permissionsStep
                    case 1: coreAIStep
                    case 2: plannerStep
                    default: readyStep
                    }
                }
                .padding(16)
            }

            Divider()

            // Footer navigation
            HStack {
                Button("Reveal Models Folder") {
                    try? FileManager.default.createDirectory(at: manager.modelsRoot, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([manager.modelsRoot])
                }
                .controlSize(.small)

                Spacer()

                Button("Previous") {
                    if step > 0 { step -= 1 }
                }
                .disabled(step == 0)
                if step == 1 && !manager.requiredCoreAIReady {
                    let hasFiles = manager.selectedInstallPackages.contains { !$0.files.isEmpty }
                    let shortfall = manager.diskSpaceShortfallBytes()
                    if manager.isDownloadingAny {
                        Button("Continue in Background") { step += 1 }
                    } else if manager.hasFailedOrStalled {
                        Button("Skip for Now") { step += 1 }
                        Button("Retry Failed") { manager.retryFailed() }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button("Skip for Now") { step += 1 }
                        let downloadLabel = manager.licensesAccepted
                            ? "Download & Install (\(ModelManager.formatBytes(manager.pendingDownloadBytes)))"
                            : "Accept & Download (\(ModelManager.formatBytes(manager.pendingDownloadBytes)))"
                        Button(downloadLabel) {
                            manager.licensesAccepted = true
                            manager.downloadAllSelected()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(shortfall > 0 || !hasFiles)
                    }
                } else if step < stepTitles.count - 1 {
                    Button("Next") { step += 1 }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Finish & Open Command Panel") {
                        manager.onboardingCompleted = true
                        if host.screenCaptureAllowed && host.accessibilityAllowed && !host.serverRunning {
                            host.startServer()
                        }
                        onClose()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            voice.typeCommand()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
        }
        .frame(minWidth: 640, minHeight: 600)
        .onAppear {
            manifestInput = manager.manifestURLString.isEmpty ? ModelManifest.defaultManifestURL : manager.manifestURLString
            refreshAll()
            if manager.manifest.packages.allSatisfy({ $0.files.isEmpty }), !manifestInput.isEmpty {
                loadingManifest = true
                Task {
                    await manager.loadManifest(from: manifestInput)
                    loadingManifest = false
                }
            }
            // Jump automatically to the first incomplete onboarding step
            if !host.screenCaptureAllowed || !host.accessibilityAllowed || !micAllowed {
                step = 0
            } else if !manager.requiredCoreAIReady {
                step = 1
            } else {
                step = 2
            }
        }
        .onReceive(pollTimer) { _ in
            if step == 0 {
                host.refreshPermissions()
                micAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            }
        }
    }

    // MARK: - Step 1: Permissions
    @ViewBuilder
    private var permissionsStep: some View {
        Text("Grant macOS permissions so ANEMLL can listen locally, read windows, and act on your behalf.")
            .font(.subheadline)
            .foregroundColor(.secondary)

        GroupBox {
            VStack(spacing: 12) {
                permissionRow(
                    title: "Accessibility",
                    subtitle: "Read visible controls, focus windows, and perform verified clicks/typing.",
                    granted: host.accessibilityAllowed,
                    actionTitle: "Grant Accessibility"
                ) {
                    host.requestAccessibility()
                }
                if !host.accessibilityAllowed {
                    MacOS27AccessibilityGuideView(revealApp: {
                        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                    })
                    .padding(.top, 4)
                }
                Divider()
                permissionRow(
                    title: "Screen Recording",
                    subtitle: "Capture exposed pixels locally for OCR and Gemma 4 E2B Vision (never uploads vaults/passwords).",
                    granted: host.screenCaptureAllowed,
                    actionTitle: "Grant Screen Recording"
                ) {
                    host.requestScreenCapture()
                }
                Divider()
                permissionRow(
                    title: "Microphone",
                    subtitle: "On-device Whisper Small EN speech recognition (\(voice.hotkeyDisplay) to listen or mute).",
                    granted: micAllowed,
                    actionTitle: "Grant Microphone"
                ) {
                    NSApp.activate(ignoringOtherApps: true)
                    let current = AVCaptureDevice.authorizationStatus(for: .audio)
                    if current == .denied || current == .restricted {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                            NSWorkspace.shared.open(url)
                        }
                        return
                    }
                    Task {
                        let ok = await AVCaptureDevice.requestAccess(for: .audio)
                        await MainActor.run {
                            micAllowed = ok
                            voice.refresh()
                            if !ok, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func permissionRow(title: String, subtitle: String, granted: Bool, actionTitle: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundColor(granted ? .green : .orange)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium))
                Text(subtitle).font(.caption).foregroundColor(.secondary)
            }
            Spacer()
            if granted {
                Text("Granted").font(.caption.weight(.medium)).foregroundColor(.green)
            } else {
                Button(actionTitle, action: action).controlSize(.small)
            }
        }
    }

    // MARK: - Step 2: Apple Core AI Models + One-Click Everything Download
    @ViewBuilder
    private var coreAIStep: some View {
        let shortfall = manager.diskSpaceShortfallBytes()
        let pending = manager.pendingDownloadBytes
        let hasManifestFiles = manager.selectedInstallPackages.contains { !$0.files.isEmpty }

        // Upfront download size, estimated duration, and one-click Install / Retry bar
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pending == 0 ? "All Selected Local Models Are Ready" : "Total Download: \(ModelManager.estimatedTimeSummary(bytes: pending))")
                            .font(.subheadline.weight(.semibold))
                        let managedName = (manager.plannerMode == .managedForge && !(manager.selectedForgePackage?.files.isEmpty ?? true))
                            ? " + \(manager.selectedForgePackage?.name ?? "ANEMLL Forge")"
                            : ""
                        Text("Installs Whisper, Gemma 4 E2B Vision, EmbeddingGemma 2\(manager.includeJeffV4 ? ", Jeff v4" : "")\(managedName) with SHA-256 verification.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if manager.hasFailedOrStalled {
                        Button("Retry Failed") {
                            manager.retryFailed()
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                    } else if pending > 0 {
                        Button(manager.isDownloadingAny ? "Downloading…" : "Install Everything") {
                            manager.downloadAllSelected()
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .disabled(manager.isDownloadingAny || shortfall > 0 || !hasManifestFiles || !manager.licensesAccepted)
                    } else {
                        Label("All Ready", systemImage: "checkmark.seal.fill")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.green)
                    }
                }

                // Upfront low disk space alert banner
                if shortfall > 0 {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "externaldrive.badge.exclamationmark")
                            .foregroundColor(.red)
                        Text("Not enough free disk space: need \(ModelManager.formatBytes(pending + ModelManager.diskHeadroomBytes)) free (including 2 GB headroom), only \(manager.hardware.freeDiskGBString). Free up \(ModelManager.formatBytes(shortfall)) or switch to Core AI Only in Step 3.")
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                    .padding(8)
                    .background(Color.red.opacity(0.08))
                    .cornerRadius(6)
                }

                // Live stall alert banner
                if manager.anyStalled {
                    HStack(spacing: 8) {
                        Image(systemName: "wifi.exclamationmark")
                            .foregroundColor(.orange)
                        Text("Download stalled — no data received. Click Retry Failed to resume where it stopped.")
                            .font(.caption)
                            .foregroundColor(.orange)
                        Spacer()
                        Button("Retry Now") { manager.retryFailed() }
                            .controlSize(.small)
                    }
                    .padding(8)
                    .background(Color.orange.opacity(0.10))
                    .cornerRadius(6)
                }

                // Live aggregate progress bar with MB/s + ETA
                if let overall = manager.overallDownloadSummary {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: overall.progress)
                        HStack {
                            Text("\(ModelManager.formatBytes(overall.downloadedBytes)) / \(ModelManager.formatBytes(overall.totalBytes))")
                                .font(.caption2.monospacedDigit())
                            Spacer()
                            if overall.stalled {
                                Text("Stalled")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundColor(.orange)
                            } else {
                                let spd = overall.speedBytesPerSec > 1024 ? ModelManager.formatSpeed(overall.speedBytesPerSec) : "Starting…"
                                let eta = overall.etaSeconds.map { " · \(ModelManager.formatETA($0))" } ?? ""
                                Text("\(spd)\(eta)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }

                Toggle("Include Jeff v4 fast selector (~1.46 GB slim Core AI bundle)", isOn: $manager.includeJeffV4)
                    .font(.caption)

                // Single click-through license & AS-IS disclaimer agreement
                HStack(alignment: .top, spacing: 6) {
                    Toggle("", isOn: $manager.licensesAccepted)
                        .labelsHidden()
                        .toggleStyle(.checkbox)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("I accept the license terms, upstream open-model terms, and AS-IS no-liability disclaimer:")
                            .font(.caption.weight(.medium))
                        HStack(spacing: 6) {
                            Link("Apache 2.0", destination: URL(string: "https://www.apache.org/licenses/LICENSE-2.0")!)
                            Text("·").foregroundColor(.secondary)
                            Link("Gemma Terms", destination: URL(string: "https://ai.google.dev/gemma/terms")!)
                            Text("·").foregroundColor(.secondary)
                            Link("Whisper (MIT)", destination: URL(string: "https://opensource.org/license/mit")!)
                            Text("·").foregroundColor(.secondary)
                            Link("Screen2AX", destination: URL(string: "https://huggingface.co/datasets/macpaw-research/Screen2AX-Tree")!)
                        }
                        .font(.caption2)
                        Text("Shipped “AS IS” with no warranties, guarantees, or promises of any kind. ANEMLL LLC and contributors disclaim all liability for any desktop actions, data loss, or damages; you assume all risk and responsibility for reviewing and authorizing actions.")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 2)
            }
            .padding(.vertical, 2)
        }

        GroupBox("Apple Core AI Models") {
            VStack(alignment: .leading, spacing: 10) {
                if let compileLabel = coreAIWarmup.statusLabel {
                    HStack(alignment: .top, spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(compileLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundColor(.orange)
                            Text(CoreAIHardware.isAppleM1Family
                                 ? "Apple M1 first-run Neural Engine compilation takes ~2–5 min. Please wait without quitting — later starts are instant."
                                 : "Compiling Neural Engine cache (~1 min first run). Later starts are instant.")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(8)
                    .background(Color.orange.opacity(0.10))
                    .cornerRadius(6)
                } else if CoreAIHardware.isAppleM1Family {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "clock.badge.exclamationmark")
                            .foregroundColor(.orange)
                        Text("Apple M1 Mac detected: after downloading, first-run Neural Engine cache compilation takes ~2–5 min for Core AI (and ~4–8 min if you enable Forge). Please let it finish without quitting or restarting — subsequent launches are instant.")
                            .font(.caption2)
                            .foregroundColor(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8)
                    .background(Color.orange.opacity(0.10))
                    .cornerRadius(6)
                }
                ForEach(manager.manifest.packages.filter { $0.kind == .coreAI }) { pkg in
                    packageRow(pkg, recommended: false)
                    if pkg.id != manager.manifest.packages.filter({ $0.kind == .coreAI }).last?.id {
                        Divider()
                    }
                }
            }
            .padding(.vertical, 4)
        }

        GroupBox("Manifest Source (models.json)") {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    TextField("https://.../models.json or http://127.0.0.1:.../models.json", text: $manifestInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.caption, design: .monospaced))
                    Button(loadingManifest ? "Loading…" : "Load Manifest") {
                        loadingManifest = true
                        Task {
                            await manager.loadManifest(from: manifestInput)
                            loadingManifest = false
                        }
                    }
                    .controlSize(.small)
                    .disabled(loadingManifest || manifestInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let notice = manager.lastNotice {
                    Text(notice)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - Step 3: Planner (ANEMLL Forge / Core AI Only / Custom URL API)
    @ViewBuilder
    private var plannerStep: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Choose Your Planner (LLM) on \(manager.hardware.chipBrand) (\(manager.hardware.physicalRAMGB) GB RAM)")
                .font(.subheadline.weight(.semibold))
            Text("Recommended for this Mac: \(manager.hardware.recommendedPlannerMode(for: manager.manifest).title)")
                .font(.caption)
                .foregroundColor(.accentColor)
        }

        if let outdated = forge.outdatedForge {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .foregroundColor(.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Outdated ANEMLL Forge Detected (v\(outdated.version)) — Update to v\(VoiceModelPaths.minimumRequiredForgeVersion) Strongly Recommended")
                            .font(.callout.weight(.bold))
                            .foregroundColor(.red)
                        Text("Pre-\(VoiceModelPaths.minimumRequiredForgeVersion) Forge lacks the fixed visual pyramid KV cache and will cause Vision & planning errors. Found \(outdated.path)\(outdated.isRunning ? " (currently running)" : "").")
                            .font(.caption)
                            .foregroundColor(.red.opacity(0.92))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack(spacing: 8) {
                    Button(forge.upgradingOutdatedForge ? "Upgrading…" : "Upgrade Forge to v\(VoiceModelPaths.minimumRequiredForgeVersion) Now") {
                        Task {
                            await forge.upgradeOutdatedForgeToBundled(hardware: manager.hardware)
                            voice.connectLocalForge()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                    .disabled(forge.upgradingOutdatedForge)
                    if let notice = forge.upgradeForgeNotice {
                        Text(notice)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
            }
            .padding(10)
            .background(Color.red.opacity(0.14))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.red.opacity(0.70), lineWidth: 1.25)
            )
            .cornerRadius(8)
        }

        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundColor(.orange)
            Text("Core AI (Step 2) gives ANEMLL Voice, Vision & Memory. Full multi-step computer control requires a Planner (LLM) such as ANEMLL Forge or a URL API — without one, ANEMLL runs in limited offline mode (Gemma 4 E2B).")
                .font(.caption)
                .foregroundColor(.primary)
        }
        .padding(8)
        .background(Color.orange.opacity(0.10))
        .cornerRadius(6)
        .onAppear {
            forge.refreshOutdatedForge()
            if manager.plannerMode == .externalForge && forgeTestResult == nil && !testingForge {
                testingForge = true
                Task {
                    let res = await manager.testExternalForge(urlString: manager.externalForgeURL)
                    forgeTestOK = res.ok
                    forgeTestResult = res.message
                    testingForge = false
                }
            }
        }

        if CoreAIHardware.isAppleM1Family {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "clock.badge.exclamationmark")
                    .foregroundColor(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Apple M1 First-Run Compilation Takes 4–8 Minutes")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.orange)
                    Text("On M1 / M1 Pro / M1 Max / M1 Ultra, ANEMLL Forge compiles its 3 Vision bundles and ANE cache on first launch or after an update. It may look busy while compiling — please do not quit or restart Forge until it finishes. Every start after that loads in seconds.")
                        .font(.caption2)
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(8)
            .background(Color.orange.opacity(0.12))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.orange.opacity(0.45), lineWidth: 0.75)
            )
            .cornerRadius(6)
        }

        Picker("Planner mode", selection: $manager.plannerMode) {
            ForEach(manager.availablePlannerModes) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .labelsHidden()
        .onChange(of: manager.plannerMode) { _, newMode in
            applyPlannerMode(newMode)
        }

        Text(manager.plannerMode.subtitle)
            .font(.caption)
            .foregroundColor(.secondary)

        if manager.plannerMode == .managedForge && !manager.downloadableForgePackages.isEmpty {
            let recID = manager.hardware.recommendedForgePackage(in: manager.manifest)?.id
            GroupBox("Select ANEMLL Forge Model") {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(manager.downloadableForgePackages) { pkg in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: manager.selectedForgePackageID == pkg.id ? "largecircle.fill.circle" : "circle")
                                .foregroundColor(manager.selectedForgePackageID == pkg.id ? .accentColor : .secondary)
                                .padding(.top, 2)
                                .onTapGesture { manager.selectedForgePackageID = pkg.id }
                            packageRow(pkg, recommended: pkg.id == recID)
                        }
                        if pkg.id != manager.downloadableForgePackages.last?.id {
                            Divider()
                        }
                    }
                }
                .padding(.vertical, 4)
            }

            GroupBox("Background Lifecycle") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(forge.isRunning ? Color.green : Color.secondary.opacity(0.5))
                            .frame(width: 8, height: 8)
                        Text("Managed ANEMLL Forge: \(forge.state.label)")
                            .font(.caption)
                        Spacer()
                        if forge.isRunning {
                            Button("Stop") { forge.stop() }.controlSize(.small)
                        } else {
                            Button("Start") {
                                forge.startIfInstalled(preferredSubpath: manager.selectedForgePackage?.installSubpath)
                            }
                            .controlSize(.small)
                            .disabled(VoiceModelPaths.resolveManagedForge(preferredSubpath: manager.selectedForgePackage?.installSubpath) == nil)
                        }
                    }
                    Toggle("Auto-unload Forge after \(forge.idleUnloadMinutes) min idle to free RAM (Core AI Gemma stays instant)", isOn: $forge.idleUnloadEnabled)
                        .font(.caption)
                }
                .padding(.vertical, 2)
            }
        } else if manager.plannerMode == .externalForge {
            let forgeVer = VoiceModelPaths.installedForgeVersionString()
            GroupBox("ANEMLL Forge \(forgeVer) · Local Server (Bundled) or Remote LAN") {
                VStack(alignment: .leading, spacing: 10) {
                    if forge.hasBundledForgeApp {
                        let ramNote = manager.hardware.physicalRAMGB >= 96
                            ? "24 GB RAM · 64K ctx"
                            : manager.hardware.physicalRAMGB >= 48
                            ? "12 GB RAM · 32K ctx"
                            : "4.25 GB RAM · 16K ctx"
                        HStack(spacing: 8) {
                            Circle()
                                .fill((forge.isRunning || forgeTestOK) ? Color.green : Color.secondary.opacity(0.5))
                                .frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Bundled ANEMLL Forge \(forgeVer) (\(ramNote) · qualified IQ2_S)")
                                    .font(.caption.weight(.medium))
                                Text("Status: \(forgeTestOK && !forge.isRunning ? "Online on \(manager.externalForgeURL)" : (forge.isWarmingUp ? "\(forge.warmingStatusLabel) (\(CoreAIHardware.isAppleM1Family ? "4–8 min" : "1–3 min") first run)" : forge.state.label))")
                                    .font(.caption2)
                                    .foregroundColor(forge.isWarmingUp ? .orange : .secondary)
                            }
                            Spacer()
                            if forge.isRunning {
                                Button("Stop Server") { forge.stop() }
                                    .controlSize(.small)
                            } else {
                                Button("Start Server") {
                                    manager.externalForgeURL = "http://127.0.0.1:8081"
                                    applyPlannerMode(.externalForge)
                                    forge.startBundledForgeAppServer(hardware: manager.hardware)
                                    Task {
                                        try? await Task.sleep(for: .seconds(2))
                                        let res = await manager.testExternalForge(urlString: manager.externalForgeURL)
                                        forgeTestOK = res.ok
                                        forgeTestResult = res.message
                                    }
                                }
                                .controlSize(.small)
                                .buttonStyle(.borderedProminent)
                            }
                        }
                        HStack(spacing: 8) {
                            Button("Open Forge App (Download Qwen4-35B IQ2_S)") {
                                _ = forge.openBundledForgeAppUI(hardware: manager.hardware)
                            }
                            .controlSize(.small)
                            Button("Reinstall / Update Forge") {
                                Task { await updater.reinstallOrUpdateForge() }
                            }
                            .controlSize(.small)
                            .disabled(updater.isBusy)
                            Button("GitHub ↗") {
                                if let url = URL(string: manager.manifest.forgeDownloadURL) {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .controlSize(.small)
                            Spacer()
                        }
                        switch updater.state {
                        case .downloadingForge(let info, let progress, let written, let total):
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text("Downloading ANEMLL Forge v\(info.displayForgeVersion)… \(Int((progress * 100).rounded()))%")
                                        .font(.caption2.weight(.medium))
                                    Spacer()
                                    if total > 0 {
                                        Text("\(ModelManager.formatBytes(written)) / \(ModelManager.formatBytes(total))")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundColor(.secondary)
                                    }
                                    Button("Cancel") { updater.cancelDownload() }
                                        .controlSize(.mini)
                                }
                                ProgressView(value: progress)
                            }
                        case .verifying(let msg):
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text(msg).font(.caption2)
                            }
                        case .forgeInstalled(let version):
                            Label("ANEMLL Forge v\(version) reinstalled from Hugging Face.", systemImage: "checkmark.circle.fill")
                                .font(.caption2)
                                .foregroundColor(.green)
                        case .failed(let message):
                            Label(message, systemImage: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundColor(.orange)
                        default:
                            EmptyView()
                        }
                        Text("First time? Click “Open Forge App” to download the qualified Qwen4-35B-A3B IQ2_S weights (higher-bit options are experimental). Forge launches with port 8081 server mode enabled automatically.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    } else {
                        Text("Run Qwen4-35B-A3B locally via ANEMLL Forge 0.2.6 (in -server mode on port 8081) or connect to another Mac on your LAN.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        HStack(spacing: 8) {
                            Button("ANEMLL Forge on GitHub ↗") {
                                if let url = URL(string: manager.manifest.forgeDownloadURL) {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .controlSize(.small)
                            Button("Qwen4-35B Weights ↗") {
                                if let url = URL(string: ModelManifest.defaultForgeWeightsURL) {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .controlSize(.small)
                            Spacer()
                        }
                    }

                    Divider()

                    HStack(spacing: 8) {
                        TextField("http://127.0.0.1:8081 or http://your-mac.local:8081", text: $manager.externalForgeURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))
                        Button(testingForge ? "Testing…" : "Test") {
                            applyPlannerMode(.externalForge)
                            testingForge = true
                            Task {
                                let res = await manager.testExternalForge(urlString: manager.externalForgeURL)
                                forgeTestOK = res.ok
                                forgeTestResult = res.message
                                testingForge = false
                            }
                        }
                        .controlSize(.small)
                        .disabled(testingForge)
                    }
                    if let result = forgeTestResult {
                        Text(result)
                            .font(.caption2)
                            .foregroundColor(forgeTestOK ? .green : .red)
                    }
                }
                .padding(.vertical, 4)
            }
        } else if manager.plannerMode == .coreAIOnly {
            GroupBox("Core AI Only · Limited Offline Mode") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Uses only the local Core AI Pack from Step 2 (Whisper Small EN + Gemma 4 E2B Vision + EmbeddingGemma 2) with zero extra downloads.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("Note: Basic single-step voice and vision commands work offline, but full multi-step agentic computer control requires ANEMLL Forge or a Custom URL API. You can connect one anytime from the menu bar → Models & Setup…")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
                .padding(.vertical, 4)
            }
        } else if manager.plannerMode == .customAPI {
            Button("Open Custom URL API Settings…") {
                voice.openCustomAPISettings?()
            }
            .controlSize(.small)
        }
    }

    // MARK: - Step 4: Ready & Test
    @ViewBuilder
    private var readyStep: some View {
        Text("You're Ready to Control Your Mac with Voice or Text")
            .font(.subheadline.weight(.semibold))

        GroupBox("Installation Summary") {
            VStack(alignment: .leading, spacing: 8) {
                summaryRow(ok: host.accessibilityAllowed && host.screenCaptureAllowed && micAllowed,
                           label: "macOS Permissions (Accessibility, Screen Recording, Mic)")
                summaryRow(ok: manager.requiredCoreAIReady,
                           label: "Apple Core AI Pack (Whisper + Gemma 4 E2B Vision + EmbeddingGemma 2)")
                plannerSummaryRow
                if manager.plannerMode == .managedForge, let variant = manager.selectedForgePackage {
                    summaryRow(ok: manager.statuses[variant.id]?.isInstalled == true,
                               label: "Selected Forge Variant: \(variant.name) (\(variant.specBadge))")
                }
            }
            .padding(.vertical, 4)
        }

        GroupBox("Preferences & Quick Test") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Launch ANEMLL Agent Host at login", isOn: $launchAtLogin)
                    .font(.subheadline)
                    .onChange(of: launchAtLogin) { _, enabled in
                        do {
                            if enabled {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                        } catch {
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }

                HStack(spacing: 10) {
                    Button("Open Command Panel (\(voice.hotkeyDisplay))") {
                        manager.onboardingCompleted = true
                        onClose()
                        voice.typeCommand()
                    }
                    .buttonStyle(.borderedProminent)
                    Menu("Wake-Up Key: \(voice.hotkeyDisplay)") {
                        ForEach(VoiceShortcut.presets, id: \.label) { preset in
                            Button(preset.label) { _ = voice.updateHotkey(preset.shortcut) }
                        }
                    }
                    .controlSize(.small)
                }
                Text("Try saying or typing: “What windows are open?”")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private var plannerSummaryRow: some View {
        switch manager.plannerMode {
        case .externalForge:
            if forgeTestOK || voice.qwenAvailability == .online {
                summaryRow(ok: true, label: "Planner (LLM): ANEMLL Forge connected (\(manager.externalForgeURL))")
            } else {
                summaryRow(ok: false, label: "Planner (LLM): ANEMLL Forge not connected yet — limited offline mode until connected in Step 3")
            }
        case .coreAIOnly:
            summaryRow(ok: false, label: "Planner (LLM): Core AI Only (Gemma 4 E2B) — limited offline mode; connect ANEMLL Forge for full multi-step control")
        case .customAPI:
            let configured = CustomAPIStore.current.isConfigured
            summaryRow(ok: configured,
                       label: configured
                        ? "Planner (LLM): Custom URL API (\(CustomAPIStore.current.shortModelName))"
                        : "Planner (LLM): Custom URL API not configured yet — limited offline mode until configured")
        case .managedForge:
            let ready = manager.selectedForgePackage.flatMap { manager.statuses[$0.id]?.isInstalled } == true
            summaryRow(ok: ready, label: "Planner (LLM): \(manager.plannerMode.title)")
        }
    }

    @ViewBuilder
    private func summaryRow(ok: Bool, label: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundColor(ok ? .green : .orange)
            Text(label).font(.caption)
        }
    }

    @ViewBuilder
    private func packageRow(_ pkg: ModelPackage, recommended: Bool) -> some View {
        let status = manager.statuses[pkg.id] ?? .missing
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(pkg.name)
                        .font(.subheadline.weight(.medium))
                    if pkg.required {
                        Text("Required")
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.14))
                            .cornerRadius(4)
                    }
                    if recommended {
                        Text("Recommended")
                            .font(.caption2.weight(.medium))
                            .foregroundColor(.green)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.14))
                            .cornerRadius(4)
                    }
                }
                if !pkg.specBadge.isEmpty {
                    Text(pkg.specBadge)
                        .font(.caption2.weight(.medium))
                        .foregroundColor(.accentColor)
                }
                Text(pkg.summary)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                switch status {
                case .installed(let bytes, _):
                    let delta = manager.outdatedBytes(for: pkg.id)
                    if delta > 0 {
                        Text("Installed · Update available (~\(ModelManager.formatBytes(delta)) changed)")
                            .font(.caption2.weight(.medium))
                            .foregroundColor(.orange)
                    } else {
                        Text("Installed · \(ModelManager.formatBytes(bytes))")
                            .font(.caption2)
                            .foregroundColor(.green)
                    }
                case .missing:
                    let fitWarning = !manager.hardware.supports(package: pkg) ? " · Needs \(pkg.minRAMGB) GB+ RAM" : ""
                    Text("Not installed · ~\(ModelManager.formatBytes(pkg.totalBytes)) download\(fitWarning)")
                        .font(.caption2)
                        .foregroundColor(fitWarning.isEmpty ? .secondary : .orange)
                case .downloading(let progress, let detail, _, _, let stalled):
                    VStack(alignment: .leading, spacing: 2) {
                        ProgressView(value: progress)
                        Text(detail)
                            .font(.caption2)
                            .foregroundColor(stalled ? .orange : .secondary)
                    }
                case .verifying:
                    Text("Verifying SHA-256 checksum…")
                        .font(.caption2)
                        .foregroundColor(.blue)
                case .failed(let msg):
                    Text(msg)
                        .font(.caption2)
                        .foregroundColor(.red)
                }
            }
            Spacer()
            switch status {
            case .installed(_, let path):
                HStack(spacing: 6) {
                    if manager.outdatedBytes(for: pkg.id) > 0 {
                        Button("Update") { manager.downloadPackage(pkg) }
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                            .disabled(pkg.files.isEmpty)
                    }
                    Button("Reveal") {
                        NSWorkspace.shared.activateFileViewerSelecting([path])
                    }
                    .controlSize(.small)
                }
            case .downloading(_, _, _, _, let stalled):
                HStack(spacing: 4) {
                    if stalled {
                        Button("Retry") {
                            manager.cancelDownload(id: pkg.id)
                            manager.downloadPackage(pkg)
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                    }
                    Button("Cancel") { manager.cancelDownload(id: pkg.id) }
                        .controlSize(.small)
                }
            case .verifying:
                ProgressView().controlSize(.small)
            case .failed:
                Button("Retry") { manager.downloadPackage(pkg) }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(pkg.files.isEmpty)
            case .missing:
                Button("Download") { manager.downloadPackage(pkg) }
                    .controlSize(.small)
                    .disabled(pkg.files.isEmpty || !manager.licensesAccepted)
            }
        }
    }

    private func refreshAll() {
        host.refreshPermissions()
        micAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        launchAtLogin = SMAppService.mainApp.status == .enabled
        manager.refreshStatuses()
    }

    private func applyPlannerMode(_ mode: PlannerSetupMode) {
        switch mode {
        case .coreAIOnly:
            forge.stop()
            voice.setQwenTest(false)
        case .managedForge:
            voice.selectQwenServer(.m5)
            voice.setQwenTest(true)
            forge.startIfInstalled(preferredSubpath: manager.selectedForgePackage?.installSubpath)
        case .externalForge:
            forge.stop()
            let lower = manager.externalForgeURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.contains("127.0.0.1") || lower.contains("localhost") || lower.isEmpty {
                voice.selectQwenServer(.m5)
            } else {
                var cfg = CustomAPIStore.current
                cfg.baseURL = manager.externalForgeURL.trimmingCharacters(in: .whitespacesAndNewlines)
                if cfg.model.isEmpty { cfg.model = "qwen4-35b-a3b" }
                CustomAPIStore.update(cfg)
                voice.selectQwenServer(.custom)
            }
            voice.setQwenTest(true)
        case .customAPI:
            forge.stop()
            voice.selectQwenServer(.custom)
            voice.setQwenTest(true)
        }
    }
}

/// Crisp vector visual guide for macOS 27's hidden `+ → Recently Requested` menu
/// and 6-row `OK` acknowledgement sheet in System & App Protection Override.
private struct MacOS27AccessibilityGuideView: View {
    let revealApp: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("How to enable on macOS 27 (System & App Protection Override)", systemImage: "hand.point.up.left.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.accentColor)
                Spacer()
                Button("Reveal App in Finder") { revealApp() }
                    .controlSize(.mini)
            }

            HStack(alignment: .top, spacing: 10) {
                // Visual Step 1: Hidden + -> Recently Requested menu
                VStack(alignment: .leading, spacing: 6) {
                    Text("1. Click + at the bottom-left")
                        .font(.caption2.weight(.semibold))
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text("+")
                                .font(.caption.bold())
                                .frame(width: 20, height: 18)
                                .background(Color.accentColor.opacity(0.25))
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.accentColor, lineWidth: 1.5))
                                .cornerRadius(4)
                            Text("−")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Spacer()
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Choose App…")
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                            Divider()
                            Text("Recently Requested")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundColor(.secondary)
                            HStack(spacing: 4) {
                                Image(systemName: "app.fill")
                                    .font(.system(size: 9))
                                    .foregroundColor(.accentColor)
                                Text("AnemllAgentHost")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.accentColor.opacity(0.18))
                            .cornerRadius(4)
                        }
                        .padding(6)
                        .background(Color(nsColor: .controlBackgroundColor))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3), lineWidth: 0.75))
                        .cornerRadius(6)
                    }
                    Text("macOS hides new apps under + → Recently Requested.")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(Color.secondary.opacity(0.06))
                .cornerRadius(8)

                // Visual Step 2: Scroll & click ALL 6 OK buttons -> Allow
                VStack(alignment: .leading, spacing: 6) {
                    Text("2. Scroll & click ALL 6 OK buttons")
                        .font(.caption2.weight(.semibold))
                    VStack(alignment: .leading, spacing: 3) {
                        guideOKRow("Photos / History / Control…", checked: true)
                        guideOKRow("Read & Monitor Everything", checked: true)
                        guideOKRow("Scroll down → 5th & 6th rows", checked: false)
                        HStack {
                            Text("Allow System & App Protection Override")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(Color.accentColor)
                                .cornerRadius(4)
                            Spacer()
                        }
                        .padding(.top, 2)
                    }
                    .padding(6)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3), lineWidth: 0.75))
                    .cornerRadius(6)
                    Text("Scroll to the bottom — Allow stays disabled until all 6 OKs are clicked.")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(Color.secondary.opacity(0.06))
                .cornerRadius(8)
            }
        }
        .padding(10)
        .background(Color.accentColor.opacity(0.06))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor.opacity(0.22), lineWidth: 1))
        .cornerRadius(8)
    }

    @ViewBuilder
    private func guideOKRow(_ label: String, checked: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "lock.fill")
                .font(.system(size: 8.5))
                .foregroundColor(.secondary)
            Text(label)
                .font(.system(size: 9.5))
                .lineLimit(1)
            Spacer()
            Text(checked ? "✓" : "OK")
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(checked ? .green : .red)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background((checked ? Color.green : Color.red).opacity(0.15))
                .cornerRadius(4)
        }
    }
}
#endif
