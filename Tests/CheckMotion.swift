import AppKit

// A local read notification should be visible along its route and should
// never become a destination for later automation.
@main @MainActor struct CheckMotion {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            let fixture = NSPanel(contentRect:NSRect(x:100,y:200,width:620,height:160),
                                  styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
            fixture.ignoresMouseEvents = true
            fixture.orderFrontRegardless()
            let id = CGWindowID(fixture.windowNumber)
            let overlay = CursorOverlay()
            let start = AgentPointer.Position.window(id:id,pid:getpid(),offset:CGPoint(x:160,y:80))
            let end = AgentPointer.Position.window(id:id,pid:getpid(),offset:CGPoint(x:460,y:80))
            try? await Task.sleep(for:.milliseconds(120))
            overlay.indicateRead(from:start,to:end)
            var centers = Set<Int>()
            for _ in 0..<18 {
                try? await Task.sleep(for:.milliseconds(22))
                guard let window = app.windows.first(where: { CGWindowID(exactly:$0.windowNumber) == ScreenAndInput.overlayWindowID && $0.isVisible }) else { continue }
                precondition(window.ignoresMouseEvents && !window.canBecomeKey && fixture.frame.contains(window.frame))
                centers.insert(Int(window.frame.midX))
            }
            print("Read feedback positions",centers.sorted())
            let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            guard centers.contains(560), (reduced || centers.count > 2), overlay.pointer.snapshot() == nil else { exit(1) }
            overlay.stop()
            fixture.orderOut(nil)
            exit(0)
        }
        app.run()
    }
}
