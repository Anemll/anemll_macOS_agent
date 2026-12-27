import Foundation

/// Synthetic inventories only. No desktop access or remote transport.
@main
struct QwenDeltaChecks {
    typealias Item = QwenAdvisor.Candidate
    typealias Messages = [[String:String]]

    final class Probe: @unchecked Sendable {
        // Transport is synchronous and invoked once per request.
        var messages: Messages = []
        var bytes = 0
        var last: [String:Any] {
            try! JSONSerialization.jsonObject(with:Data(messages.last!["content"]!.utf8)) as! [String:Any]
        }
        var turnBytes: Int { messages.last!["content"]!.utf8.count }
        func reply(_ payload: Data, id: Int) throws -> Data {
            let body = try JSONSerialization.jsonObject(with:payload) as! [String:Any]
            messages = body["messages"] as! Messages
            bytes = payload.count
            return Data(#"{"choices":[{"message":{"content":"\#(id)"},"finish_reason":"stop"}]}"#.utf8)
        }
    }

    static func main() throws {
        let revision = UUID()
        let base = ["New Message","Inbox","Sent Messages","Archive","Save Attachment","Search","Preferences",
                    "Reply All","Forward","Move to Trash","Print Document","Copy Address"].map { Item(kind:.control,name:$0) }
        var changed = base
        changed[1] = Item(kind:.control,name:"Calendar")
        var expanded = changed
        expanded.insert(Item(kind:.control,name:"Downloads"),at:1)
        let probe = Probe()
        var advisor = QwenAdvisor()
        @discardableResult
        func send(_ items: [Item], id: Int = 1, scene: UUID? = revision, server: QwenAdvisor.Server = .m5,
                  short: Bool = true, question: Bool = false) throws -> QwenAdvisor.Advice {
            try advisor.request("Find Calendar",approved:items,revision:scene,question:question,server:server,
                                useShortPrompt:short) { try probe.reply($0,id:id) }
        }
        func full() {
            precondition(probe.messages.count == 2 && probe.last["candidates"] != nil)
        }
        try send(changed)
        full()
        let fullBytes = probe.turnBytes, wire = probe.bytes
        advisor.reset()
        try send(base)
        let prefix = probe.messages
        let result = try send(changed,id:13)
        precondition(result == .match(changed[1]) && probe.messages.count == 4)
        precondition(Array(probe.messages.prefix(2)) == prefix && probe.messages[2]["content"] == "1")
        precondition(probe.last["candidates"] == nil && probe.last["remove"] as? [Int] == [2])
        precondition(probe.last["add"] as? [String] == ["13 Calendar"])
        print("Replacement, user content bytes",fullBytes,"→",probe.turnBytes,"whole HTTP body",wire,"→",probe.bytes)
        let inserted = try send(expanded,id:14)
        precondition(inserted == .match(expanded[1]) && probe.last["add"] as? [String] == ["14 Downloads"])
        let retained = try send(expanded,id:13)
        precondition(retained == .match(expanded[2]) && probe.messages.count == 8 && probe.last.count == 1)
        try send(expanded)
        full()
        try send(changed)
        full()
        try send(base,scene:UUID())
        full()
        try send(base,scene:nil)
        full()
        try send(changed,scene:nil)
        full()
        try send(base,server:.m6)
        try send(changed,server:.m6)
        full()
        precondition(!probe.messages[1]["content"]!.contains("Inbox"))
        try send(base)
        try send(changed,short:false)
        full()
        try send(changed)
        try send(changed,question:true)
        full()
        try send(base)
        var swapped = base
        swapped.swapAt(1,2)
        try send(swapped)
        full()
        try send(base)
        var differentKind = base
        differentKind[1] = Item(kind:.tab,name:"Inbox")
        try send(differentKind)
        full()
        try send(base)
        do {
            try send(changed,id:2)
            preconditionFailure("Retired ID accepted")
        } catch QwenAdvisor.Failure.malformedOutput {}
        try send(changed)
        full()
        let single = [base[1]]
        try send(single)
        try send([changed[1]])
        full()
        let large = (1...QwenAdvisor.limit).map { Item(kind:.control,name:"Test control \($0)") }
        var revised = large
        revised[3] = changed[1]
        try send(large)
        let high = try send(revised,id:QwenAdvisor.limit + 1)
        precondition(high == .match(revised[3]) && probe.last["remove"] as? [Int] == [4])
        do {
            try send(revised,id:4)
            preconditionFailure("Retired ID accepted after an unchanged turn")
        } catch QwenAdvisor.Failure.malformedOutput {}
        do {
            try send(changed + [Item(kind:.window,name:"user@example.test")])
            preconditionFailure("Private label accepted")
        } catch QwenAdvisor.Failure.invalidInput {}
        try send(base)
        full()
        print("Prefix isolation, compact replacement, additions, unchanged IDs, retired IDs and resets passed.")
        guard CommandLine.arguments.dropFirst() == ["--local-only"] else { return }
        advisor.reset()
        for (items,text,expected) in [(base,"Find Inbox",base[1]),(changed,"Find Calendar",changed[1]),
                                     (expanded,"Find Downloads",expanded[1])] {
            let start = ContinuousClock.now
            let reply: QwenAdvisor.Advice
            do {
                reply = try advisor.request(text,approved:items,revision:revision,question:false,server:.m5,
                                            useShortPrompt:true) {
                    let data = try QwenAdvisor.Connection().send($0,live:true,server:.m5)
                    if let json = try JSONSerialization.jsonObject(with:data) as? [String:Any],
                       let choices = json["choices"] as? [[String:Any]] {
                        print("M5 expected model",json["model"] as? String == QwenAdvisor.Server.m5.model,
                              "choices",choices.count,"finish",choices.first?["finish_reason"] as? String ?? "missing")
                    }
                    return data
                }
            } catch {
                print("M5 rejected reply",error)
                exit(1)
            }
            print("M5 matched",reply == .match(expected),"prompt",advisor.promptTokens ?? -1,
                  "cached",advisor.cachedTokens ?? -1,"time",start.duration(to:.now))
            guard reply == .match(expected) else { exit(1) }
        }
    }
}
