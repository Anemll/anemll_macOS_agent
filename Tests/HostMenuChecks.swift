import AppKit
import SwiftUI

/// Render our own SwiftUI views off screen. Exercise the real issuance path
/// with an isolated named pasteboard and a server that never listens.
@main @MainActor
struct HostMenuChecks {
    static func main() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let vm = HostViewModel(credentialBoard:board)
        let session = ActionSession(token:vm.token)
        session.setEnabled(true)
        let server = LocalHTTPServer(bindHost:"127.0.0.1",port:51232,session:session)
        vm.attachFixture(server)
        defer { vm.stopServer() }
        let initial = vm.token
        vm.copyOwnerCredential()
        precondition(board.string(forType:.string) == initial)
        precondition(board.types?.contains(.init("org.nspasteboard.ConcealedType")) == true)
        precondition(board.types?.contains(.init("org.nspasteboard.TransientType")) == true)
        try vm.createClient(name:"Pi reader",scopes:[.metadata,.text])
        let first = vm.clientGrants.first!
        let secret = board.string(forType:.string)!
        precondition(secret != initial && session.authorize(header:secret,query:nil)?.scopes == first.scopes)
        board.clearContents()
        board.setString("Synthetic user copy",forType:.string)
        vm.revokeClient(first.id)
        precondition(session.authorize(header:secret,query:nil) == nil)
        precondition(board.string(forType:.string) == "Synthetic user copy")
        for (name,scopes) in [("Pi reader",[ClientScope.metadata,.text]),
                              ("Window controller",[.metadata,.text,.actions]),
                              (String(repeating:"W",count:64),[.metadata,.pixels])] {
            try vm.createClient(name:name,scopes:Set(scopes))
        }
        let last = board.string(forType:.string)!
        do {
            try vm.createClient(name:"pi READER",scopes:[.metadata])
            preconditionFailure("Duplicate credential")
        } catch ClientGrantError.duplicateName {}
        precondition(board.string(forType:.string) == last && vm.clientGrants.count == 3)
        try await render("access",ClientAccessView(done:{}).padding(12).frame(width:400).environmentObject(vm))
        try await render("menu",ContentView().environmentObject(vm))
        vm.rotateToken()
        precondition(initial != vm.token && vm.clientGrants.isEmpty && board.string(forType:.string) == nil)
        precondition(session.authorize(header:last,query:nil) == nil)
        vm.copyOwnerCredential(debug:true)
        let url = URLComponents(string:board.string(forType:.string)!)!
        let viewer = url.queryItems!.first!.value!
        precondition(viewer != vm.token && session.authorize(header:viewer,query:nil) == nil)
        precondition(session.authorize(header:nil,query:viewer,viewerRoute:true)?.isDebug == true)
        vm.suspendPanel()
        precondition(board.string(forType:.string) == nil)
        precondition(session.authorize(header:nil,query:viewer,viewerRoute:true) == nil)
        if CommandLine.arguments.contains("--expiry") {
            let otherBoard = NSPasteboard.withUniqueName()
            defer { otherBoard.releaseGlobally() }
            let other = HostViewModel(credentialBoard:otherBoard)
            other.copyOwnerCredential()
            precondition(otherBoard.string(forType:.string) == other.token)
            otherBoard.clearContents()
            otherBoard.setString("Newer copy", forType:.string)
            let start = ContinuousClock.now
            try vm.createClient(name:"Timer test",scopes:[.metadata])
            let secret = board.string(forType:.string)!
            try await Task.sleep(until:start + .seconds(59), tolerance:.zero)
            precondition(board.string(forType:.string) == secret, "Cleared early")
            while board.string(forType:.string) != nil && ContinuousClock.now < start + .seconds(61) {
                try await Task.sleep(for:.milliseconds(50), tolerance:.zero)
            }
            let elapsed = start.duration(to:.now)
            precondition(board.string(forType:.string) == nil, "Credential still present after 61s")
            precondition(elapsed >= .seconds(60) && elapsed < .seconds(61))
            precondition(session.authorize(header:secret,query:nil) != nil)
            precondition(otherBoard.string(forType:.string) == "Newer copy")
            withExtendedLifetime(other) {}
            print("The isolated copy expired after",elapsed,"and the grant and newer copy survived.")
        }
        print("Client grant menu, duplicate names, revocation, clipboard preservation and token rotation passed.")
    }

    static func render<V: View>(_ name: String,_ view: V) async throws {
        let host = NSHostingView(rootView:view)
        let window = NSPanel(contentRect:NSRect(x:0,y:0,width:400,height:515),
                             styleMask:[.nonactivatingPanel,.borderless],backing:.buffered,defer:false)
        window.contentView = host
        window.appearance = NSAppearance(named:.darkAqua)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for:.milliseconds(130))
        let size = host.fittingSize
        print(name, "minimum",size)
        precondition(size.width <= 401 && size.height <= 515, "Menu content is clipped")
        let rep = host.bitmapImageRepForCachingDisplay(in:host.bounds)!
        host.cacheDisplay(in:host.bounds,to:rep)
        let data = rep.representation(using:.png,properties:[:])!
        try data.write(to:URL(fileURLWithPath:"build/cc19/menu-" + name + ".png"))
    }
}
