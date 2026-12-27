import AppKit
import Carbon.HIToolbox

// Deliver Carbon messages directly to this test process, never to the system.
@main
struct VoiceShortcutChecks {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        var toggles = 0
        let hotkey = VoiceHotKey { toggles += 1 }
        try hotkey.register()
        defer { hotkey.unregister() }
        func event(_ kind: Int) {
            var event: EventRef?
            precondition(CreateEvent(nil,OSType(kEventClassKeyboard),UInt32(kind),0,0,&event) == noErr)
            defer { ReleaseEvent(event) }
            var key = EventHotKeyID(signature:0x414E4343,id:1)
            precondition(SetEventParameter(event,EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),MemoryLayout<EventHotKeyID>.size,&key) == noErr)
            precondition(SendEventToEventTarget(event,GetApplicationEventTarget()) == noErr)
            RunLoop.current.run(until:Date().addingTimeInterval(0.03))
        }
        event(kEventHotKeyPressed)
        event(kEventHotKeyPressed)
        event(kEventHotKeyReleased)
        precondition(toggles == 1)
        event(kEventHotKeyPressed)
        event(kEventHotKeyReleased)
        precondition(toggles == 2)
        print("Option-A registered. Test-only presses toggled twice and ignored repeat.")
    }
}
