import Foundation

/// Read-only vocabulary. The worker never receives titles, handles or window IDs.
/// Even a syntactically valid reply can't expand the scope beyond the request.
enum DesktopRead: Equatable {
    case tabs(TabQuery, otherWindow: Bool)
    case alternate

    // The only implemented scopes are the front app's current window and
    // its single identifiable alternative. Never default a named destination
    // to an unrelated app. Titles can themselves contain prepositions.
    static func validateScope(request: String, appName: String) throws {
        let text = TabQuery.instructionWords(request)
        let app = VoiceEndpoint.words(appName)
        let wrongApp = VoiceFailure("Bring the app you mean to the front, then ask about its tabs.")
        let words = Set(text.split(separator: " "))
        if !words.isDisjoint(with: ["windows", "monitors", "displays", "screens", "apps", "applications"]) {
            throw VoiceFailure("Choose one window. Ask about this window or the other one.")
        }
        let current = [app, app + " browser", app + " app", "my browser", "this app", "the browser", "this application"]
        if let match = text.firstMatch(of:#/\btabs?(?: (?:are |is )?(?:active|selected|open))? (?:in|within|from|on) (.+)$/#),
           !match.1.split(separator:" ").contains("window"), !current.contains(String(match.1)) {
            throw wrongApp
        }
        if let match = text.firstMatch(of:#/^(?:in|within|from|on) (.+?) (?:what|which|can|could|please|show|read|list|find|locate|tell)\b/#),
           !match.1.split(separator:" ").contains("window"), !current.contains(String(match.1)) {
            throw wrongApp
        }
        if let owner = request.firstMatch(of:#/([\p{L}\d]+)['’]s (?:active |open |selected )?tabs?\b/#) {
            let name = VoiceEndpoint.words(String(owner.1))
            guard name == "window" || app.split(separator: " ").last.map(String.init) == name else {
                throw wrongApp
            }
        }
    }

    static func isCandidate(_ text: String, hasPair: Bool) -> Bool {
        guard let normalized = TabQuery.inspectionText(text) else { return false }
        let words = Set(normalized.split(separator: " "))
        return !words.isDisjoint(with: ["tab", "tabs"]) ||
            (hasPair && normalized.range(of: #"\b(?:other|second|alternate)(?: one)?$"#,
                                         options: .regularExpression) != nil)
    }

    // Mention the previous pair only for a relative reference. Including it
    // on unrelated title searches can bias the model toward ACTIVE or PAIR.
    static func referencesPair(_ request: String) -> Bool {
        let text = TabQuery.instructionWords(request)
        let words = Set(text.split(separator: " "))
        return !words.contains("window") && (!words.isDisjoint(with:
            ["other", "second", "alternate", "unselected", "inactive"]) ||
            text.contains(" isn t selected"))
    }

    static func resolve(_ reply: String, request: String, appName: String) throws -> Self? {
        guard reply != "NONE" else { return nil }
        try validateScope(request: request, appName: appName)
        let invalid = VoiceFailure("Couldn’t confirm the requested tabs. Specify a tab title or window.")
        guard isCandidate(request, hasPair: true), VoiceCommand.usableText(reply) else { throw invalid }
        let normalized = TabQuery.instructionWords(request)
        let words = Set(normalized.split(separator: " "))
        if reply == "PAIR" {
            guard referencesPair(request) else { throw invalid }
            return .alternate
        }
        guard words.contains("tab") || words.contains("tabs") else { throw invalid }
        let parts = reply.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, ["FRONT", "BACK"].contains(parts[0]) else { throw invalid }
        let other = parts[0] == "BACK"
        let scoped = " " + normalized + " "
        let app = VoiceEndpoint.words(appName)
        let explicitOther = ["other", "another", "second", "background"].contains {
            scoped.contains(" \($0) window ") ||
            (!app.isEmpty && scoped.contains(" \($0) \(app) window "))
        }
        // A request for a different app must never quietly read the front window.
        if words.contains("window") && !explicitOther {
            guard ["this","current","front","focused","active"].contains(where: {
                scoped.contains(" \($0) window ") || (!app.isEmpty && scoped.contains(" \($0) \(app) window "))
            }) else { throw VoiceFailure("Specify this window or the other window of the front app.") }
        }
        guard other == explicitOther else { throw invalid }
        // For a list or selection, a noun immediately modifying "tab" may
        // name an app. Only accept the actual front app or a generic qualifier.
        // FIND is separate because its modifier can be a literal title.
        if parts[1] == "ACTIVE" || parts[1] == "LIST" {
            var prefix = normalized.split(separator: " ").prefix { $0 != "tab" && $0 != "tabs" }
            while let word = prefix.last, ["open","active","current","selected","focused",
                                          "browser","front","visible"].contains(word) {
                prefix = prefix.dropLast()
            }
            if let modifier = prefix.last, !["a","the","all","my","these","those","this","your","our",
                "its","s","of","which","what","show","read","list","name","many","any"].contains(modifier),
               app.isEmpty || !(" " + prefix.joined(separator:" ")).hasSuffix(" " + app) {
                throw invalid
            }
        }
        switch (parts[1], parts.count) {
        case ("ACTIVE", 2): return .tabs(.active, otherWindow: other)
        case ("LIST", 2):
            // Keep singular requests narrow even if the worker proposed a list.
            if words.isDisjoint(with:["tabs","titles","names"]) {
                guard !words.isDisjoint(with:["showing","displaying","selected","active","focused"]) else { throw invalid }
                return .tabs(.active, otherWindow: other)
            }
            return .tabs(.list, otherWindow: other)
        case ("FIND", 3):
            let term = VoiceEndpoint.words(String(parts[2]))
            let source = " " + VoiceEndpoint.words(request) + " "
            guard !term.isEmpty, term.count <= 80, source.contains(" " + term + " ") else { throw invalid }
            return .tabs(.find(term), otherWindow: other)
        default: throw invalid
        }
    }
}

/// One pair the user actually saw. Resolve by fresh object identity, never by ordinal.
/// The in-process title fingerprint detects a recycled element without storing its text.
struct TabPair<ID: Equatable> {
    struct Item: Equatable {
        let id: ID
        let titleFingerprint: Int
        let selected: Bool

        init(id: ID, title: String, selected: Bool) {
            self.id = id
            self.titleFingerprint = title.hashValue
            self.selected = selected
        }
    }

    let pid: pid_t
    let otherWindow: Bool
    private let window: ID
    private let focused: ID
    private let active: Item
    private let alternate: Item
    private let expiry: ContinuousClock.Instant

    init?(pid: pid_t, window: ID, focused: ID, otherWindow: Bool, items: [Item],
          matches: [Int], partial: Bool, now: ContinuousClock.Instant = .now) {
        guard !partial, matches.count == 2, matches.allSatisfy(items.indices.contains),
              items.filter(\.selected).count == 1 else { return nil }
        let pair = matches.map { items[$0] }
        guard let current = pair.first(where: \.selected), let other = pair.first(where: { !$0.selected }),
              current.id != other.id, items.filter({ $0.id == current.id || $0.id == other.id }).count == 2
            else { return nil }
        self.pid = pid
        self.window = window
        self.focused = focused
        self.otherWindow = otherWindow
        active = current
        alternate = other
        expiry = now + .seconds(120)
    }

    func otherIndex(pid: pid_t, window: ID, focused: ID, items: [Item], partial: Bool,
                    now: ContinuousClock.Instant = .now) -> Int? {
        guard now < expiry, self.pid == pid, !partial, self.window == window,
              self.focused == focused, items.filter(\.selected).count == 1,
              items.filter({ $0.id == active.id || $0.id == alternate.id }).count == 2,
              items.contains(active) else { return nil }
        return items.firstIndex(of: alternate)
    }
}

/// A request for a window's tab inventory. App names are discovered at
/// runtime. Only an explicit selection verb can create a switch request.
struct TabIntent: Equatable {
    enum Goal: Equatable {
        case names, count, active, position(Int), named(String), adjacent(Int)
    }
    let goal: Goal
    let owner: String?
    let followUp: Bool
    let select: Bool

    /// Give the local chooser the search that is still unfinished and the
    /// actual neighborhood of each result. The chooser has no AX handles.
    struct Refinement {
        let name: String
        let text: String

        static func parse(_ text:String,after goal:Goal?,matches:Int) -> Self? {
            guard case .named(let name) = goal, (2...9).contains(matches),
                  VoiceCommand.usableText(text), text.count <= 220, !VoiceCommand.isDictation(text),
                  !VoiceCommand.isQuestion(text), TabQuery.instructionWords(text) == VoiceEndpoint.words(text)
            else { return nil }
            let words = Set(VoiceEndpoint.words(text).split(separator:" "))
            guard words.isDisjoint(with:["no","not","don","dont","never","avoid","without","unless","if","then",
                "cancel","quit","delete","remove","send","launch","paste","type","copy","select","switch","open",
                "click","go","close","buy","except","instead","or","and","screen","page","window","menu","mute"]),
                  !text.lowercased().split(whereSeparator:{ !$0.isLetter && !$0.isNumber && $0 != "-" }).contains("stop"),
                  !words.isDisjoint(with:["tab","one","it","that","left","right","next","before","after",
                        "last","first","middle","between","meant","called","named","previous"]) else { return nil }
            return Self(name:name,text:text)
        }

        var prompt: String {
            "Prior request: switch to \(name) tab. User now clarifies (speech may be misheard): \(text). Which of these tabs? Match relative position using the labeled neighbors."
        }

        enum Constraint: Equatable { case unconstrained, neighbor(Int), ambiguous }
        /// Resolve geometry against the ordered accessibility strip. Compare
        /// contiguous title words so a shared product name in a different
        /// order cannot silently displace a more specific landmark.
        func constraint(_ titles:[String],selected:Int?,indices:[Int]) -> Constraint {
            let words = VoiceEndpoint.words(text)
            guard let relation = words.firstMatch(of:#/\b(left of|right of|before|after) (?:the )?(.+)$/#) else {
                return .unconstrained
            }
            let delta = ["left of","before"].contains(String(relation.1)) ? -1 : 1
            let clue = Array(relation.2.split(separator:" ").prefix(12))
            let anchor: Int
            if let first = clue.first, ["current","active","selected","this"].contains(first), let selected {
                anchor = selected
            } else {
                let names = titles.map { " " + VoiceEndpoint.words($0) + " " }
                var found = [Int]()
                for length in (1...max(1,clue.count)).reversed() {
                    let phrase = " " + clue.prefix(length).joined(separator:" ") + " "
                    found = names.indices.filter { names[$0].contains(phrase) }
                    if !found.isEmpty { break }
                }
                guard found.count == 1, let unique = found.first else { return .ambiguous }
                anchor = unique
            }
            return indices.contains(anchor+delta) ? .neighbor(anchor+delta) : .ambiguous
        }

        func choices(_ titles:[String],selected:Int?,indices:[Int]) -> [String] {
            func title(_ i:Int) -> String {
                String(titles[i].prefix(48)) + (i == selected ? " (active)" : "")
            }
            return indices.map { i in
                let left = i > 0 ? "Immediately right of \(title(i-1))." : "First tab."
                let right = i+1 < titles.count ? "Immediately left of \(title(i+1))." : "Last tab."
                return "Tab \(i+1): \(title(i)). \(left) \(right)"
            }
        }
    }

    // Keep a strong boundary around a recognition repair. Only the noun
    // slot in a tab switch can be repaired, never an arbitrary utterance.
    // The caller always requires confirmation before acting on a repair.
    static func repair(_ input:String, recent:Bool) -> String? {
        let words = VoiceEndpoint.words(input)
        guard words == TabQuery.instructionWords(input), !VoiceCommand.isDictation(input) else { return nil }
        if let correction = words.firstMatch(of:#/^no i (?:don t|didn t) mean .{1,50} i meant ((?:switch to|select) (?:the )?tab .+)$/#),
           TabIntent.parse(String(correction.1),apps:[],recent:false)?.select == true {
            return String(correction.1)
        }
        guard Set(words.split(separator:" ")).isDisjoint(with:["not","no","never","don","dont","if","unless","without","instead","cancel","stop","then","or","and"]) else { return nil }
        let stripped = words.replacingOccurrences(of:#"^(?:(?:ok|okay|yes|yeah|please) )+"#,with:"",options:.regularExpression)
        if let match = stripped.firstMatch(of:#/^(?:switch to|go to|select) (.+?) (?:tap|top) (in|on|within) (.+)$/#) {
            return "switch to \(match.1) tab \(match.2) \(match.3)"
        }
        if let match = stripped.firstMatch(of:#/^(?:switch to|go to|select) (?:the )?(?:top|tap) (.+)$/#) {
            return "switch to tab " + String(match.1)
        }
        if let match = stripped.firstMatch(of:#/^(?:switch to|go to|select) (.+) (?:top|tap)$/#) {
            return "switch to " + String(match.1) + " tab"
        }
        if recent, let match = stripped.firstMatch(of:#/^(?:(?:this|it) is )?(?:top|tap) (.+)$/#) {
            return "switch to tab " + String(match.1)
        }
        return nil
    }

    /// A correction refines the previous target. It cannot carry over an
    /// approval. The controller resolves it against a fresh inventory.
    static func refinement(_ input: String) -> String? {
        guard VoiceCommand.usableText(input), !VoiceCommand.isDictation(input) else { return nil }
        let words = VoiceEndpoint.words(input)
        let terms = Set(words.split(separator:" "))
        guard terms.isDisjoint(with:["not","no","never","don","dont","unless","without","if",
            "instead","except","cancel","stop","delete","remove","close","send","open","launch",
            "paste","type","click","buy","switch","select","go","quit","window","windows"]) else { return nil }
        let explicit = words.firstMatch(of:#/^(?:(?:ok|okay|yeah|yes|actually|sorry) )*(?:i (?:meant|mean|said)|i was referring to|the one (?:with|called|named|that says)|it (?:s|has)|look for) (.+)$/#)
        if let explicit { return String(explicit.1) }
        let subject = words.replacingOccurrences(of:#"^(?:(?:yeah|yes|ok|okay|actually|please|the) )+"#,with:"",options:.regularExpression)
        guard subject.split(separator:" ").count <= 6, terms.isDisjoint(with:["maybe","think","could","would",
            "how","why","can","what","when","where","which","who","is","show","tell","read","list",
            "thanks","you","do","mute","ahead","again","other","first","second","screen","page","link","contents",
            "content","analyze","analyse","describe","summarize","explain","menu"]) else { return nil }
        return subject.isEmpty ? nil : subject
    }

    // Only a literal, unique answer to "Which tab?" can directly complete
    // an earlier switch. A descriptive guess still needs confirmation.
    static func literalAnswer(_ clue: String, titles: [String]) -> Int? {
        let name = clue.replacingOccurrences(of:#"^(?:the |tab (?:called |named |number )?)+|(?: tab| please)+$"#,
                                             with:"",options:.regularExpression)
            .replacingOccurrences(of:#"(?<=\d) (?=[a-z]\b)"#,with:"",options:.regularExpression)
        guard !name.isEmpty, name.count <= 80,
              Set(name.split(separator:" ")).isDisjoint(with:["yes","yeah","ok","okay","tab","tap","or","and","maybe","please"]),
              let match = try? TabQuery.find(name).resolve(titles,selected:nil), match.1.count == 1
        else { return nil }
        return match.1.first
    }

    /// Ignore conversational filler and compare whole words. A single
    /// candidate must account for all grounded clues. Conflicting terms
    /// never resolve to the first or highest-ranked tab by default.
    static func refinedGoal(_ clue: String, titles: [String]) -> Goal? {
        let filler: Set<Substring> = ["a","the","an","and","or","one","for","my","that","this","with",
            "its","it","has","s","called","named","title","tab","tabs","icon","logo","says","please"]
        let parts = clue.split(separator:" ").filter { !filler.contains($0) }
        if parts.count == 1, let n = position(String(parts[0])) { return .position(n) }
        if let full = try? TabQuery.find(parts.joined(separator:" ")).resolve(titles,selected:nil) {
            return full.1.count == 1 ? .position(full.1[0]+1) : nil
        }
        let labels = titles.map { Set(VoiceEndpoint.words($0).split(separator:" ")) }
        let evidence = Set(parts.filter { word in
            (word.count >= 2 || word.contains(where:\.isNumber)) && labels.contains { $0.contains(word) }
        })
        // A notification count must not win by itself when spoken
        // alongside a name. Never silently discard a version or device ID.
        guard !evidence.isEmpty,
              parts.filter({ $0.contains(where:\.isNumber) }).allSatisfy(evidence.contains),
              !parts.contains(where:{ $0.contains(where:\.isLetter) }) ||
                  evidence.contains(where:{ $0.contains(where:\.isLetter) }) else { return nil }
        let matches = labels.indices.filter { evidence.isSubset(of:labels[$0]) }
        guard matches.count == 1, let index = matches.first else { return nil }
        return .position(index+1)
    }

    static func parse(_ input: String, apps: [String], recent: Bool) -> Self? {
        guard VoiceCommand.usableText(input), !VoiceCommand.isDictation(input) else { return nil }
        let instruction = TabQuery.instructionWords(input)
        var text = instruction
        let words = Set(instruction.split(separator:" "))
        guard !text.isEmpty, words.isDisjoint(with:["not","no","never","don","dont","without","unless","except",
                "if","then","avoid","close","delete","remove","paste","type","dictate","insert","instead",
                "explain","windows","window","screens","hypothetically","imagine","apps","applications"]) else { return nil }
        let hasTab = !words.isDisjoint(with:["tab","tabs"])
        text = text.replacingOccurrences(of:#"^(?:ok |okay |and |please |(?:can|could|would|will) you |i (?:want|need) you to )+| (?:please|for me)$"#,
                                         with:"",options:.regularExpression)
        var owner: String?
        if hasTab {
            text = text.replacingOccurrences(of:" tab is in ",with:" tab in ")
            for suffix in [" browser"," app"] where text.hasSuffix(suffix) {
                let base = String(text.dropLast(suffix.count))
                let names = apps.map(VoiceEndpoint.words)
                if !names.contains(where:{ text.hasSuffix(" in " + $0) }),
                   names.contains(where:{ base.hasSuffix(" in " + $0) }) { text = base }
            }
            // Resolve an explicit scope before a modifier. In “the Notes tab
            // in Editor”, Notes may itself be a running app.
            let names = Set(apps.map(VoiceEndpoint.words)).filter { !$0.isEmpty }.sorted { $0.count > $1.count }
            let bounded = " " + instruction + " "
            let selectVerb = text.firstMatch(of:#/^(?:switch|go|select|activate|bring|open|change|take|navigate)\b/#) != nil
            let patterns = [
                (#"\b(?:in|on|within|from) "#, #"(?=$| (?:please|what|which|how|can|tell|show|list|read|look|check|count|switch|go|select|change|open|activate|bring|to|and|do|are|right|currently)\b)"#),
                (#"^"#, #" (?=(?:please|what|which|how|can|tell|show|list|read|look|check|count|switch|go|select|change|activate|bring)\b)"#),
                (#"\bdoes "#, #" (?=have\b)"#),
                (#"(?<=^switch to )|(?<=^go to )|(?<=^select )"#, #" (?=(?!tab\b).+ tab$)"#),
                (#"(?<=^switch )|(?<=^change )"#, #" (?=to (?:the )?.*\btab\b)"#),
                (#"\b"#, selectVerb
                    ? #" s (?=(?:open |active |current )?tabs?\b)| (?=tab (?:number )?\w+$)"#
                    : #" s (?=(?:open |active |current )?tabs?\b)| (?=(?:open |active |current )?tabs\b|(?:active|selected|current) tab\b|tab is (?:active|selected|open)\b)"#)
            ]
            for (prefix,suffix) in patterns {
                for app in names where bounded.contains(" " + app + " ") {
                    let escaped = NSRegularExpression.escapedPattern(for:app)
                    let pattern = "(?:" + prefix + ")" + escaped + "(?:" + suffix + ")"
                    guard let span = text.range(of:pattern,options:.regularExpression) else { continue }
                    owner = app
                    text.replaceSubrange(span,with:" ")
                    text = VoiceEndpoint.words(text)
                    break
                }
                if owner != nil { break }
            }
        }
        func result(_ goal: Goal, select: Bool = false, relative: Bool = false) -> Self {
            Self(goal:goal,owner:owner,followUp:owner == nil && recent && (!hasTab || relative),select:select)
        }
        func named(_ term: String, select: Bool) -> Self? {
            // Never consume quoted words as an app name, action or ordinal.
            var name = term
            if instruction != VoiceEndpoint.words(input) {
                guard term == "literal", instruction.split(separator:" ").filter({ $0 == "literal" }).count == 1,
                      let quote = input.firstMatch(of:#/(?:^|\s)["“‘']([^"”’']+)["”’']/#) else { return nil }
                name = VoiceEndpoint.words(String(quote.1))
            }
            guard !name.isEmpty, name.count <= 80 else { return nil }
            return result(.named(name),select:select,relative:select)
        }
        if !hasTab {
            guard recent else { return nil }
            if text.firstMatch(of:#/^(?:how many|count)(?: are| do i have| of them| are there| do we have| is there| have i got| them| currently)*(?: open| opens| opened)?$/#) != nil { return result(.count) }
            if text.firstMatch(of:#/^(?:(?:what|what s|which)(?: are| is)? |(?:list|read|show|tell|give|name)(?: me)? )?(?:(?:their|the|those|these|them|all|they|are|open|of|ones) )*(?:names?|titles?|called|they called|them|name of each)$/#) != nil { return result(.names) }
            if text.firstMatch(of:#/^(?:which|what) (?:one |one is |is |s )?(?:active|selected|current)$/#) != nil { return result(.active) }
            if let match = text.firstMatch(of:#/^(?:(switch to|go to|select|activate|bring up|change to|show|read|what is|what s) (?:the )?)?(?:number )?(\w+)(?: one)?$/#),
               let n = position(String(match.2)) {
                let select = match.1.map { !["show","read","what is","what s"].contains($0) } ?? false
                return result(.position(n),select:select)
            }
            return nil
        }
        // An unresolved app or window qualifier cannot silently target
        // whatever happens to be in front.
        if text.firstMatch(of:#/\b(?:in|from|within|on) \w+/#) != nil { return nil }
        if let match = text.firstMatch(of:#/^(?:switch over to|switch to|switch|change to|go to|take me to|navigate to|select|activate|bring up|open) (?:the |my )?(.+)$/#) {
            let subject = String(match.1)
            guard words.isDisjoint(with:["and","or","new","another","create","move","send","reload","click"]),
                  !subject.contains(" tabs") else { return nil }
            if subject == "tab" { return nil }
            let term: String
            if let title = subject.firstMatch(of:#/^tab (?:(?:to|called|named|titled|number|with the title|with|for|containing|that says|that has|by the name of) )?(?:the )?(.+)$/#) {
                term = String(title.1)
            } else if subject.hasSuffix(" tab") {
                term = String(subject.dropLast(4))
            } else { return nil }
            if ["next","previous","prior"].contains(term) { return result(.adjacent(term == "next" ? 1 : -1),select:true,relative:true) }
            if let index = position(term) { return result(.position(index),select:true,relative:true) }
            guard !term.isEmpty, term.count <= 80, !["other","same","current","active"].contains(term) else { return nil }
            return named(term,select:true)
        }
        guard TabQuery.inspectionText(input) != nil else { return nil }
        if let match = text.firstMatch(of:#/^(?:what is |what s |read |show |name |what is the name of |what s the name of )?(?:the )?(?:tab (?:number )?(\w+)|(\w+) tab)$/#),
           let word = match.1 ?? match.2, let n = position(String(word)) { return result(.position(n),relative:true) }
        if text.firstMatch(of:#/^(?:what|which) (?:is |s )?(?:the |my )?(?:name of (?:the )?)?(?:current|selected|active|front) tab(?: called| name| title)?$/#) != nil {
            return result(.active)
        }
        if let query = TabQuery.parse(text) {
            switch query {
            case .active: return result(.active)
            case .find(let term): return named(term,select:false)
            case .list: break
            }
        }
        let terms = Set(text.split(separator:" "))
        guard terms.isSubset(of:["tabs","tab","names","name","titles","title","look","at","all","check","these",
            "read","off","me","the","a","my","what","s","which","how","many","open","opened","opens","do","i","have",
            "we","there","are","is","list","please","show","tell","give","count","number","of","browser","visible",
            "currently","you","see","find","identify","any","enumerate","called","and","their","out","got","can","your",
            "them","they","total","right","now","get","take"]) else { return nil }
        if !terms.isDisjoint(with:["count","many","number"]), terms.isDisjoint(with:["name","names","title","titles","called"]) { return result(.count,relative:true) }
        guard terms.contains("tabs") || terms.contains("names") || terms.contains("titles") else { return nil }
        return result(.names)
    }

    func resolve(_ titles: [String], selected: Int?) throws -> (String,[Int]) {
        guard !titles.isEmpty else { throw VoiceFailure("This window exposes no tab titles to Accessibility.") }
        let count = titles.count == 1 ? "1 tab" : "\(titles.count) tabs"
        let index: Int
        switch goal {
        case .names:
            let (list, matches) = try TabQuery.list.resolve(titles,selected:selected)
            return (list + " · " + count, matches)
        case .count:
            return (count + " open",[])
        case .active:
            return try TabQuery.active.resolve(titles,selected:selected)
        case .named(let term):
            return try TabQuery.find(term).resolve(titles,selected:selected)
        case .position(let number):
            guard number > 0 else { throw VoiceFailure("Tab numbering starts at 1.") }
            index = number - 1
        case .adjacent(let direction):
            guard let selected else { throw VoiceFailure("Couldn’t confirm the active tab.") }
            index = selected + direction
        }
        guard titles.indices.contains(index) else { throw VoiceFailure("There are \(count) in this window.") }
        return ("Tab \(index+1)" + (index == selected ? " (active)" : "") + " · " +
                String(titles[index].prefix(120)),[index])
    }

    private static func position(_ word: String) -> Int? {
        let cardinal = ["one","two","three","four","five","six","seven","eight","nine","ten"]
        let ordinal = ["first","second","third","fourth","fifth","sixth","seventh","eighth","ninth","tenth"]
        if let n = cardinal.firstIndex(of:word) ?? ordinal.firstIndex(of:word) { return n + 1 }
        return Int(word.replacingOccurrences(of:#"(?<=\d)(?:st|nd|rd|th)$"#,with:"",options:.regularExpression))
    }
}
