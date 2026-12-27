import Foundation

/// Only the final utterance can authorize a native operation. Candidate
/// similarity and the model's choice can help locate a target, never grant a press.
struct NativeRequest {
    enum Intent { case inspect, select, activate }
    let intent: Intent
    let target: String
    let words: String
    private(set) var referringBack = false

    init(_ text: String) {
        let normalized = VoiceEndpoint.words(text)
        let phrase = normalized.replacingOccurrences(of: #"^(?:(?:ok|okay|so|please|now) )+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #" please$"#, with: "", options: .regularExpression)
        words = phrase
        if let lookup = phrase.firstMatch(of:#/^(?:where is|where s|can you see|do you see|show me|locate|find|point to|point at|i see|i can see) (?:the )?(.+?)(?: button| row| checkbox)?$/#) {
            intent = .inspect
            target = String(lookup.1)
            return
        }
        let forbidden: Set<Substring> = ["if", "unless", "never", "not", "no", "except", "before", "after",
            "maybe", "might", "whether", "instead", "avoid", "imagine", "hypothetically", "nor", "but"]
        guard SpeechChoice.eligible(text), !VoiceCommand.isQuestion(text), !text.contains("?"),
              !VoiceCommand.isDictation(text), TabQuery.instructionWords(text) == normalized,
              forbidden.isDisjoint(with: phrase.split(separator: " ")) else {
            intent = .inspect
            target = ""
            return
        }
        // A description followed by a separate imperative is an indirect
        // request. Resolve its referent locally, then ask before acting.
        if let reference = phrase.firstMatch(of:#/^(?:.* )?there (?:is|s) (?:a |an |the )?([\w]+(?: [\w]+){0,4}?) (?:button|link|row|control)(?: there| here)? (?:please )?(?:click|press|tap) (?:on )?(?:that|it)$/#) {
            intent = .activate
            target = String(reference.1)
            referringBack = true
            return
        }
        // Restrict automatic execution to an imperative and its entire object.
        // Unknown phrasings can still locate a control in the read-only search.
        if let match = phrase.firstMatch(of: #/^(click on|click|double click|press|hit|tap|activate|open|run|choose|pick|select|highlight|connect to|connect|jump into|switch to|toggle|enable|disable|turn on|turn off) (?:the )?(.+?)(?: button| menu item| checkbox| switch| row)?$/#) {
            intent = ["select","highlight"].contains(match.1) ? .select : .activate
            target = String(match.2)
        } else if phrase.range(of: #"^(?:exit|enter|leave|zoom|send|submit|publish|delete|remove|quit|close|pay|buy|purchase|sign in|sign out|log in|log out|export|save|print|undo|redo)\b"#,options:.regularExpression) != nil {
            intent = .activate
            target = phrase
        } else {
            intent = .inspect
            target = phrase.replacingOccurrences(of: #"^(?:show me|find|locate|where is|i (?:can )?see|look for|point (?:to|at)|describe|read)(?: the)? "#,with:"",options:.regularExpression)
                .replacingOccurrences(of: #" (?:button|row|menu item|checkbox)$"#,with:"",options:.regularExpression)
        }
    }

    func names(_ label: String) -> Bool {
        !target.isEmpty && VoiceEndpoint.words(label) == target
    }

    // A device, account, or file ID with digits is literal, even when another
    // label sounds very similar. Never substitute a different ID.
    func preservesIdentifiers(in label: String) -> Bool {
        let ids = target.split(separator:" ").filter { token in
            token.contains(where:\.isNumber) && token.contains(where:\.isLetter)
        }
        let parts = Set(VoiceEndpoint.words(label).split(separator:" "))
        return ids.allSatisfy { parts.contains($0) }
    }
}

/// Bounded, pure-Swift multi-step planner for compound desktop requests
/// (e.g., "use Screen Sharing to connect to Remote Mac", "open Safari and click Pricing").
/// Requires an affirmative app operation and an unambiguous installed app.
/// A mere mention of an app cannot cause a launch.
/// Every step is re-observed and verified fresh before execution.
struct VoicePlan: Equatable, Sendable {
    enum Step: Equatable, Sendable {
        case openApp(DesktopDirectory.AppEntry)
        case act(String)
    }

    static let maxSteps = 3
    let steps: [Step]

    private static let negations: Set<Substring> = [
        "not", "no", "never", "don", "dont", "without", "avoid", "cancel", "stop", "except",
        "cannot", "cant", "won", "wouldn", "shouldn", "couldn"
    ]

    private static let trailingNoise: Set<String> = [
        "app", "application", "program", "window", "please", "now", "right now", "for me"
    ]

    /// Extract a bounded 2-to-3 step plan when an utterance references an
    /// installed app AND includes a follow-up goal to perform inside it.
    /// Returns nil for single-step commands, questions, dictation, or negations.
    static func parse(_ text: String, installedApps: [DesktopDirectory.AppEntry]) -> VoicePlan? {
        guard VoiceCommand.usableText(text),
              !VoiceCommand.isMute(text),
              !VoiceCommand.isDictation(text),
              !VoiceCommand.isQuestion(text),
              !installedApps.isEmpty else { return nil }

        let norm = VoiceEndpoint.words(text)
        let tokens = norm.split(separator: " ")
        guard tokens.count >= 4, tokens.count <= 32 else { return nil }
        guard Set(tokens).isDisjoint(with: negations) else { return nil }

        // A trailing owner is valid only with an independent imperative.
        // Greedy (.+) splits on the LAST connector so labels like "Sign In" stay intact.
        if let match = norm.firstMatch(of:#/^(.+) (?:via|using|through|with|in) (.+)$/#),
           TabQuery.instructionWords(text) == norm, SpeechChoice.eligible(text),
           let app = DesktopDirectory.resolveApp(String(match.2),in:installedApps) {
            let command = String(match.1)
            guard ScreenLabels.accepts(command), NativeRequest(command).intent != .inspect else { return nil }
            return VoicePlan(steps:[.openApp(app),.act(command)])
        }

        // Avoid splitting single-app launch commands ("open screen sharing app").
        if case .open(let single) = try? VoiceCommand.resolve(text, label: "OPEN"),
           DesktopDirectory.resolveApp(single, in: installedApps) != nil {
            return nil
        }

        // Build candidate normalized app names + aliases (prefer longest spans first,
        // require >= 3 chars to avoid matching short filler words like "go" or "in").
        var bySpan = [String: [DesktopDirectory.AppEntry]]()
        for app in installedApps {
            var forms = Set<String>()
            let main = VoiceEndpoint.words(app.name)
            if main.count >= 3 { forms.insert(main) }
            for alias in app.aliases where alias.count >= 3 {
                forms.insert(alias)
            }
            for form in forms {
                bySpan[form, default: []].append(app)
            }
        }

        // Only consider unambiguous app spans (mapping to exactly one installed app).
        let uniqueSpans: [(words: [Substring], app: DesktopDirectory.AppEntry)] = bySpan.compactMap { span, apps in
            guard apps.count == 1, let app = apps.first else { return nil }
            let parts = span.split(separator: " ")
            guard !parts.isEmpty else { return nil }
            return (parts, app)
        }.sorted { lhs, rhs in
            if lhs.words.count != rhs.words.count { return lhs.words.count > rhs.words.count }
            return lhs.app.name.count > rhs.app.name.count
        }

        // Locate the earliest unambiguous installed app mention in the utterance
        // (must appear near the beginning: within the first 5 words).
        var matchedApp: DesktopDirectory.AppEntry?
        var matchEndIndex: Int?
        var matchStartIndex: Int?

        outer: for start in 0..<min(tokens.count, 5) {
            for candidate in uniqueSpans {
                let end = start + candidate.words.count
                guard end <= tokens.count else { continue }
                if Array(tokens[start..<end]) == candidate.words {
                    matchedApp = candidate.app
                    matchStartIndex = start
                    matchEndIndex = end
                    break outer
                }
            }
        }

        guard let app = matchedApp, let startIdx = matchStartIndex, let endIdx = matchEndIndex else {
            return nil
        }

        // Don't hijack "find/where is <app> tab/window" lookups that belong to TabQuery/WorldModel.
        // An app mention alone (including reported speech) cannot authorize a launch.
        let prefix = tokens[..<startIdx].joined(separator: " ")
        guard SpeechChoice.eligible(text), TabQuery.instructionWords(text) == norm,
              prefix.range(of: #"^(?:(?:please|now|okay|ok) )*(?:open|use|start|launch|activate|switch to|jump into|go to|bring up)(?: the)?$"#,
                           options: .regularExpression) != nil else { return nil }

        let tailTokens = Array(tokens[endIdx...])
        guard !tailTokens.isEmpty else { return nil }

        // Strip leading glue connectors ("app", "to", "and", "then", "so i can", "please").
        let remainder = stripGlue(tailTokens.joined(separator: " "))
        guard remainder.count >= 3, !trailingNoise.contains(remainder) else { return nil }

        // Don't convert tab/window queries like "in Safari tabs" into a multi-step plan.
        if remainder == "tab" || remainder == "tabs" || remainder == "window" || remainder == "windows" {
            return nil
        }

        // Split chained follow-up steps ("connect to remote host and click sign in", "connect to remote host then click sign in")
        // while keeping total steps capped at maxSteps (3).
        let actions = splitSubActions(remainder)
        guard !actions.isEmpty, actions.count < maxSteps else { return nil }

        var steps: [Step] = [.openApp(app)]
        for action in actions {
            steps.append(.act(action))
        }
        return steps.count >= 2 ? VoicePlan(steps: steps) : nil
    }

    private static func stripGlue(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            #"^(?:app|application|window)\b\s*"#,
            #"^(?:and\s+then|then|and|to|so\s+i\s+can|so\s+we\s+can|so\s+you\s+can|please)\b\s*"#,
        ]
        var changed = true
        while changed {
            changed = false
            for pattern in prefixes {
                if let range = text.range(of: pattern, options: .regularExpression) {
                    text.removeSubrange(range)
                    text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                }
            }
        }
        return text
    }

    private static func splitSubActions(_ text: String) -> [String] {
        // Split on explicit sequence connectors (" and then ", " then ") first,
        // and only split on " and " when both sides look like separate clauses (>= 2 words each)
        // so label names like "Run and Debug" stay intact.
        let seqPattern = #"\s+(?:and\s+then|then)\s+"#
        let primaryParts = splitRegex(text, pattern: seqPattern)
        var result = [String]()
        for part in primaryParts {
            let clean = stripGlue(part)
            guard clean.count >= 2 else { continue }
            let andParts = splitRegex(clean, pattern: #"\s+and\s+"#)
            if andParts.count == 2,
               andParts[0].split(separator: " ").count >= 2,
               andParts[1].split(separator: " ").count >= 2 {
                result.append(stripGlue(andParts[0]))
                result.append(stripGlue(andParts[1]))
            } else {
                result.append(clean)
            }
        }
        return result.filter { !$0.isEmpty }
    }

    private static func splitRegex(_ text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [text] }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [text] }
        var parts = [String]()
        var cursor = 0
        for m in matches {
            if m.range.location > cursor {
                parts.append(ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor)))
            }
            cursor = m.range.location + m.range.length
        }
        if cursor < ns.length {
            parts.append(ns.substring(from: cursor))
        }
        return parts
    }
}
