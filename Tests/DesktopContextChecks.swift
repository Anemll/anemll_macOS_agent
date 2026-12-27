import Foundation

@main
struct DesktopContextChecks {
    static func main() async throws {
        typealias Pair = TabPair<Int>
        let origin = ContinuousClock.now
        let first = Pair.Item(id: 7, title: "Overview", selected: true)
        let other = Pair.Item(id: 8, title: "Overview", selected: false)
        let extra = Pair.Item(id: 9, title: "Other", selected: false)
        func pair(_ items: [Pair.Item], _ matches: [Int], partial: Bool = false) -> Pair? {
            Pair(pid: 101, window: 2, focused: 1, otherWindow: true,
                 items: items, matches: matches, partial: partial, now: origin)
        }
        guard let prior = pair([first, other, extra], [0, 1]) else { fatalError("Pair missing") }
        precondition(pair([first, other], [0, 1], partial: true) == nil)
        precondition(pair([first, other, extra], [0, 1, 2]) == nil)
        precondition(pair([first, other, extra], [1, 2]) == nil)
        precondition(pair([first, other, other], [0, 1]) == nil)
        precondition(pair([first, other], [0, 2]) == nil)
        func index(_ items: [Pair.Item], pid: pid_t = 101, window: Int = 2, focused: Int = 1,
                   partial: Bool = false, age: Int = 1) -> Int? {
            prior.otherIndex(pid: pid, window: window, focused: focused, items: items,
                             partial: partial, now: origin + .seconds(age))
        }
        precondition(index([other, extra, first]) == 0)
        precondition(index([other, first], window: 3) == nil)
        precondition(index([other, first], focused: 3) == nil)
        precondition(index([other, first], pid: 102) == nil)
        precondition(index([other, first], partial: true) == nil)
        precondition(index([other, first], age: 120) == nil)
        precondition(index([other, other, first]) == nil)
        precondition(index([first, extra]) == nil)
        precondition(index([first, .init(id: 8, title: "Changed", selected: false)]) == nil)
        precondition(index([other, .init(id: 7, title: "Overview", selected: false)]) == nil)

        let requests: [(String, String, DesktopRead?)] = [
            ("Which tabs are open in my other window?", "BACK LIST", .tabs(.list, otherWindow: true)),
            ("Show me the research tab in the other Safari window", "BACK FIND Research", .tabs(.find("research"), otherWindow: true)),
            ("What tab is selected in the other window?", "BACK ACTIVE", .tabs(.active, otherWindow: true)),
            ("Point to the other one", "PAIR", .alternate),
            ("What are the tabs called in this window?", "FRONT LIST", .tabs(.list, otherWindow: false)),
            ("In Safari, which tab is active?", "FRONT ACTIVE", .tabs(.active, otherWindow: false)),
            ("What are my other window’s tabs called?", "BACK LIST", .tabs(.list, otherWindow: true)),
            ("What tab is the other window showing?", "BACK LIST", .tabs(.active, otherWindow: true)),
            ("Can you find the tab titled Design?", "FRONT FIND Design", .tabs(.find("design"), otherWindow: false)),
            ("Delete all tabs in the other window", "NONE", nil),
            ("How do I open another tab?", "NONE", nil),
            ("Never show my tabs", "NONE", nil)
        ]
        for (text, label, expected) in requests {
            let parsed = try DesktopRead.resolve(label, request: text, appName: "Safari")
            precondition(parsed == expected)
        }
        for (text, label) in [
            ("In Editor Pro, which tab is active?", "FRONT ACTIVE"),
            ("Show all Editor Pro open tabs", "FRONT LIST"),
            ("Do I have any tabs open in Editor Pro?", "FRONT LIST"),
            ("What are the tabs on both displays?", "FRONT LIST"),
            ("Please avoid reporting the active tab.", "FRONT ACTIVE"),
            ("Show me the other one", "BACK LIST"), ("List tabs", "BACK LIST"),
            ("Show tabs in the other window", "FRONT LIST"),
            ("Show tabs in the other Notes window", "BACK LIST"),
            ("List the tabs in Preview", "FRONT LIST"),
            ("Show Preview’s open tabs", "FRONT LIST"),
            ("What tabs are open in all windows?", "FRONT LIST"),
            ("Show my tabs", "FRONT FIND Secret"), ("List tabs", "FRONT LIST then send"),
            ("Open the tab", "OPEN"), ("Paste into Pi list tabs", "FRONT LIST"),
            ("Where is the notes tab?", "FRONT FIND Notes\nOPEN")
        ] {
            do {
                _ = try DesktopRead.resolve(label, request: text, appName: "Safari")
                fatalError("Accepted invalid response: \(label)")
            } catch is VoiceFailure {}
        }
        precondition(!DesktopRead.isCandidate("Paste into Pi find the research tab", hasPair: true))
        precondition(!DesktopRead.isCandidate("What about the other one?", hasPair: false))
        precondition(!DesktopRead.isCandidate("Open Safari", hasPair: true))
        precondition(TabQuery.parse("Do I have a tab named New Project open?") == .find("new project"))
        precondition(TabQuery.parse("Is the tab titled “Sign Up” selected?") == .find("sign up"))
        precondition(TabQuery.parse("Find a tab called Australian Open") == .find("australian open"))
        precondition(TabQuery.parse("Do I have a tab named \"Australian Open\"?") == .find("australian open"))
        precondition(TabQuery.parse("Find the tab called News in the other window") == nil)
        precondition(TabQuery.parse("Find the tab named ‘Stop and Close’") == .find("stop and close"))
        precondition(TabQuery.parse("Show me my selected tab.") == .active)
        precondition(TabQuery.parse("Find the tab named “Selected”") == .find("selected"))
        precondition(TabQuery.parse("Find the tab titled “Never Switch”") == .find("never switch"))
        precondition(!DesktopRead.isCandidate("Explain “show me the other tab”",hasPair:true))
        precondition(!DesktopRead.isCandidate("Never find a tab named “Notes”",hasPair:true))
        precondition(DesktopRead.referencesPair("Which of those tabs isn't selected?"))
        precondition(!DesktopRead.referencesPair("Which of those tabs is selected?"))
        precondition(!DesktopRead.referencesPair("Find the tab called “The Other One”"))
        precondition(!DesktopRead.referencesPair("List tabs in my other window"))
        for text in ["Please open a new tab", "Never show me the selected tab",
                     "If I had a Research tab what would it say?", "Tell me about the other kind of indentation.",
                     "Don't find the X tab", "How do I change the selected tab?",
                     "Which tab should I switch to?", "Switch to the other one"] {
            precondition(TabQuery.parse(text) == nil, text)
            precondition(!DesktopRead.isCandidate(text,hasPair:true), text)
        }
        print("Desktop scope, response validation, pair identity, reordering, drift and timeout passed.")
        func intent(_ text: String, recent: Bool = false) -> TabIntent? {
            TabIntent.parse(text, apps:["Notes","Safari","Editor","Editor Pro","X"],recent:recent)
        }
        for (request, goal, owner, select) in [
            ("Look at tabs in Safari", TabIntent.Goal.names, "safari", false),
            ("What are the names of my open Editor Pro tabs?",.names,"editor pro",false),
            ("How many tabs does Safari have open?",.count,"safari",false),
            ("Editor Pro, show my tabs",.names,"editor pro",false),
            ("In Safari, can you tell me how many tabs are open?",.count,"safari",false),
            ("How many tabs are open in Safari, and what are their names?",.names,"safari",false),
            ("Which tab is active in Safari?",.active,"safari",false),
            ("Switch to the Forge Research tab in Safari",.named("forge research"),"safari",true),
            ("Switch to the Notes tab in Editor",.named("notes"),"editor",true),
            ("Switch to the “Notes in Safari” tab in Editor",.named("notes in safari"),"editor",true),
            ("Select the “three” tab in Editor",.named("three"),"editor",true),
            ("Switch to Safari tab three",.position(3),"safari",true),
            ("OK, switch to Safari 35B tab",.named("35b"),"safari",true),
            ("Switch to Editor Pro budget tab",.named("budget"),"editor pro",true),
            ("Select the X tab in Safari",.named("x"),"safari",true),
            ("Go to tab number three in Safari",.position(3),"safari",true),
            ("Switch to the 3rd tab in Editor Pro",.position(3),"editor pro",true),
            ("Please select tab 3 in Safari",.position(3),"safari",true),
            ("What is the third tab in Editor?",.position(3),"editor",false),
            ("Change to the next tab in Safari",.adjacent(1),"safari",true),
            ("Can you find the Notes tab in Safari?",.named("notes"),"safari",false)
        ] {
            precondition(intent(request) == TabIntent(goal:goal,owner:owner,followUp:false,select:select),
                         "Unexpected intent for \(request): \(String(describing:intent(request)))")
        }
        precondition(intent("Show me the Notes tab") == TabIntent(goal:.named("notes"),owner:nil,followUp:false,select:false))
        for (request, goal, select) in [
            ("How many opens?",TabIntent.Goal.count,false),("How many are there?",.count,false),
            ("What the name?",.names,false), ("What are they called?",.names,false),
            ("Tell me their names",.names,false), ("Which one is selected?",.active,false),
            ("Switch to the third one",.position(3),true),("Select number 3",.position(3),true),
            ("Three",.position(3),false),("3",.position(3),false)
        ] {
            precondition(intent(request) == nil,request)
            precondition(intent(request,recent:true) == TabIntent(goal:goal,owner:nil,followUp:true,select:select),
                         "Unexpected continuation for \(request): \(String(describing:intent(request,recent:true)))")
        }
        for request in [
            "What tabs are open in Missing App?", "How many tabs in Safari or Editor?",
            "Switch to tab 3 in Notes Pro", "Switch to the Notes tab in Missing App",
            "What tabs are open in all windows?", "Which tabs are open in the other window?",
            "Paste into Pi switch to the X tab in Safari", "Do not select tab 3", "Open a new tab",
            "How do I switch to tab three?", "Imagine I said switch to the X tab",
            "Select the third tab and close it", "Tell me about the song “Switch to the Notes tab”"
        ] { precondition(intent(request,recent:true) == nil,request) }
        let productTitles = ["Running Qwen4-35B server mode", "Qwen40", "ChatGPT", "(4) Home / X"]
        for name in ["Qwen 4","Qwen4","Qwen 4 35 B"] {
            let result = try intent("Switch to " + name + " tab")!.resolve(productTitles,selected:3)
            precondition(result.1 == [0],name)
        }
        precondition(TabIntent.literalAnswer("qwen 4",titles:productTitles) == 0)
        precondition(TabIntent.refinedGoal("qwen 4",titles:productTitles) == .position(1))
        precondition(TabIntent.refinedGoal("missing 4",titles:productTitles) == nil)
        precondition(TabIntent.refinedGoal("qwen 4",titles:["Qwen40","(4) Home / X"]) == nil)
        precondition(TabIntent.literalAnswer("chat gpt",titles:productTitles) == 2)
        precondition(TabIntent.literalAnswer("qwen 4",titles:productTitles+["Qwen 4 Overview"]) == nil)
        let titles = ["Overview","Research","Forge Research"]
        let correction = TabIntent.refinement("yeah, I meant 35B, it has GitHub icon")!
        precondition(TabIntent.refinedGoal(correction,titles:["Running Qwen4-35B server mode","Research"]) == .position(1))
        precondition(TabIntent.refinedGoal("research",titles:titles) == nil)
        precondition(TabIntent.refinedGoal("overview research",titles:titles) == nil)
        precondition(TabIntent.refinedGoal("forge",titles:titles) == .position(3))
        precondition(TabIntent.refinement("don't switch to research") == nil)
        let counted = try intent("How many tabs?")!.resolve(titles,selected:0)
        precondition(counted.0 == "3 tabs open" && counted.1.isEmpty)
        let named = try intent("Switch to the Forge Research tab")!.resolve(titles,selected:0)
        precondition(named.0.contains("Forge Research") && named.1 == [2])
        let mixed = try intent("Switch to the Research tab")!.resolve(titles,selected:0)
        precondition(mixed.1 == [1,2])
        for request in ["Switch to tab 0","Switch to tab 4","Switch to the previous tab"] {
            do {
                _ = try intent(request)!.resolve(titles,selected:0)
                fatalError("Out-of-range request accepted")
            } catch is VoiceFailure {}
        }
        print("Native inventory, scoped commands, follow-ups and numeric target checks passed.")
        guard CommandLine.arguments.count == 2 else { return }
        let model = GemmaClassifier(executable: URL(fileURLWithPath: CommandLine.arguments[1]))
        defer { model.unload() }
        for (text, _, expected) in requests {
            let start = ContinuousClock.now
            let reply = try await model.desktopRead(text, folder: GemmaClassifier.defaultFolder)
            let actual = try DesktopRead.resolve(reply, request: text, appName: "Safari")
            precondition(actual == expected, "\(text) returned \(reply)")
            print(text, "→", reply, start.duration(to: .now))
        }
        print("Native Gemma desktop requests passed. No desktop observations or actions.")
    }
}
