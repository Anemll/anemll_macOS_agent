import Foundation

@main
struct JeffChooserChecks {
    static func main() async {
        CCTrace.event("synthetic.jeff.start")
        typealias C = JeffChooser.Candidate
        var failed = 0
        func check(_ ok: Bool, _ name: String) { if !ok { failed += 1 }; print(ok ? "ok  " : "FAIL", name) }

        // Offline: request shape and reply parsing.
        let shown = [C(name:"Sent",kind:"row"),C(name:"Drafts",kind:"row"),C(name:"Archive \"old\"",kind:"button")]
        let body = try! JeffChooser.body("unsent messages",app:"Mail",window:"Inbox",shown:shown,adapter:nil,profile:.seed)
        let text = String(decoding:body,as:UTF8.self)
        check((try? JSONSerialization.jsonObject(with:body)) != nil, "body is valid JSON")
        check(text.range(of:"\"app\"")!.lowerBound < text.range(of:"\"request\"")!.lowerBound, "request is the last state field")
        let v2 = try! JeffChooser.body("unsent messages",app:"Mail",window:"Inbox",shown:shown,adapter:"macos",profile:.v2)
        let encoded = String(decoding:v2,as:UTF8.self)
        check(encoded.hasPrefix(#"{"state":{"window":"Inbox","request":"unsent messages"},"#), "v2 trained state shape")
        check(encoded.contains(#""c2":"Drafts (row)""#) && encoded.contains(#""adapter":"macos""#), "v2 criteria and adapter")
        check(JeffChooser.Profile.v2.endpoint.absoluteString == "http://127.0.0.1:8797/v1/systemone" &&
              JeffChooser.Profile.seed.endpoint.port == 8796, "versions use separate loopback servers")
        check((try? JeffChooser.body("x",app:"A",window:"W",shown:[],adapter:nil)) == nil, "empty shortlist refused")
        func reply(_ choice: String, _ p: Double) -> Data {
            Data("{\"answers\":{\"target\":{\"choice\":\"\(choice)\",\"probabilities\":{\"\(choice)\":\(p)}}},\"timings\":{\"total_ms\":64}}".utf8)
        }
        check((try? JeffChooser.decode(reply("c2",0.9),count:3,threshold:0.7))?.index == 1, "confident pick accepted")
        check((try? JeffChooser.decode(reply("c2",0.5),count:3,threshold:0.7))?.index == nil, "unsure pick becomes none")
        check((try? JeffChooser.decode(reply("none",0.99),count:3,threshold:0.7))?.index == nil, "none stays none")
        check((try? JeffChooser.decode(reply("c9",0.9),count:3,threshold:0.7)) == nil, "out-of-range pick refused")
        check((try? JeffChooser.decode(Data("{}".utf8),count:3,threshold:0.7)) == nil, "malformed reply refused")
        let prompt = JeffPrompt.text(window: "Rex", env: "Rex · partial", request: "Select claude", options: ["claude (row) · sidebar list · left"], codes: ["A", "B"])
        check(prompt.contains("\"env\": \"Rex · partial\"") && prompt.contains("A: c1: claude (row)") && prompt.contains("B: none:"), "in-process JeffPrompt supports v4 env + structured options")

        // Optional loopback smoke check through the same shadow path as the host.
        if CommandLine.arguments.contains("--live") {
            let version = JeffShadow.profile
            var shadow = JeffShadow()
            if let i = CommandLine.arguments.firstIndex(of:"--adapter"), i + 1 < CommandLine.arguments.count {
                let adapter = CommandLine.arguments[i + 1]
                shadow.rank = { request,app,window,items in
                    try await JeffChooser(profile:version,adapter:adapter,threshold:0)
                        .choose(request,app:app,window:window,shown:items)
                }
            }
            do {
                let start = ContinuousClock.now
                let work = shadow.start("unsent messages",app:"Mail",window:"Inbox",items:shown)
                guard let pick = await work.value else { throw JeffChooser.Failure.offline }
                let elapsed = CCTrace.milliseconds(since:start)
                // The indirect phrase is a quality probe. Keep its result visible
                // even when transport works and the adapter chooses incorrectly.
                print("quality probe · unsent messages · expected Drafts · matched",pick.index == 1)
                let direct = await shadow.start("Select Drafts",app:"Mail",window:"Inbox",items:shown).value
                check(direct?.index == 1, "explicit target round trip")
                CCTrace.event("synthetic.jeff.complete",["version":version.rawValue,"port":version.port,
                    "items":shown.count,"picked":pick.index.map { $0+1 } ?? 0,
                    "confidence_pct":Int(pick.confidence*100),"ms":Int(pick.modelMilliseconds)])
                try await Task.sleep(for:.milliseconds(100))
                print("live v\(version.rawValue) port \(version.port)", pick.index.map { shown[$0].name } ?? "none", "confidence", pick.confidence,
                      "model ms", pick.modelMilliseconds, "round trip ms", elapsed)
            } catch { check(false,"live: no server reply (\(error))") }
        }
        exit(failed == 0 ? 0 : 1)
    }
}
