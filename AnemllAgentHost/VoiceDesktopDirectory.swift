import AppKit
import ApplicationServices
import Foundation

/// Spotlight supplements the launch catalog with names only. A download, a
/// developer build or a copy on another disk must never become an executable
/// target just because the system has indexed it.
@MainActor final class LocalAppIndex: NSObject {
    static let shared = LocalAppIndex()
    private let query = NSMetadataQuery()
    private(set) var names = Set<String>()

    func start() {
        guard !query.isStarted else { return }
        query.searchScopes = [NSMetadataQueryLocalComputerScope]
        query.predicate = NSPredicate(format:"kMDItemContentType == %@", "com.apple.application-bundle")
        for name in [Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate] {
            NotificationCenter.default.addObserver(self,selector:#selector(refresh),name:name,object:query)
        }
        query.start()
    }

    @objc private func refresh() {
        query.disableUpdates()
        defer { query.enableUpdates() }
        var found = Set<String>()
        for case let item as NSMetadataItem in query.results {
            guard let path = item.value(forAttribute:NSMetadataItemPathKey) as? String,
                  !path.contains(".app/"), !path.contains("/."), !path.contains("/Library/"),
                  !path.contains("/Contents/"), !path.hasPrefix("/System/") else { continue }
            let url = URL(fileURLWithPath:path)
            guard url.pathExtension.lowercased() == "app" else { continue }
            let name = url.deletingPathExtension().lastPathComponent
            if SpeechScene.eligible(name) { found.insert(name) }
        }
        names = found
        CCTrace.event("apps.indexed",["names":names.count])
    }

    func knownName(_ query: String) -> String? {
        let key = VoiceEndpoint.words(query).replacingOccurrences(of:" ",with:"")
        guard !key.isEmpty else { return nil }
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)
        return names.union(running).first { VoiceEndpoint.words($0).replacingOccurrences(of:" ",with:"") == key }
    }
}

/// Live, read-only inventory of known installed programs (with aliases),
/// running apps, foreground terminal tools, visible windows across apps,
/// and the active app's closed menu bar (AXMenuBar).
/// Never stores AXUIElement handles, field values, screenshots or terminal output.
struct DesktopDirectory: Sendable {
    struct AppEntry: Equatable, Sendable {
        let name: String
        let url: URL
        let bundleID: String?
        let aliases: [String]
    }

    struct WindowEntry: Equatable, Sendable {
        let pid: pid_t
        let appName: String
        let title: String
        let isFrontmost: Bool
    }

    struct MenuEntry: Equatable, Sendable {
        let title: String
        let path: [String]
        let enabled: Bool

        var displayPath: String { path.joined(separator: " → ") }
    }

    enum MenuCoverage: Equatable, Sendable {
        case complete
        case partial(String)
        case unavailable(String)
    }

    struct Snapshot: Sendable {
        var frontApp: String?
        var frontPID: pid_t?
        var installedApps: [AppEntry]
        var runningApps: [String]
        var terminalTools: [String]
        var windows: [WindowEntry]
        var menus: [MenuEntry]
        var menuCoverage: MenuCoverage

        init(frontApp: String? = nil, frontPID: pid_t? = nil, installedApps: [AppEntry] = [],
             runningApps: [String] = [], terminalTools: [String] = [], windows: [WindowEntry] = [],
             menus: [MenuEntry] = [], menuCoverage: MenuCoverage = .unavailable("not_read")) {
            self.frontApp = frontApp
            self.frontPID = frontPID
            self.installedApps = installedApps
            self.runningApps = runningApps
            self.terminalTools = terminalTools
            self.windows = windows
            self.menus = menus
            self.menuCoverage = menuCoverage
        }

        var enabledMenuLabels: [String] {
            var seen = Set<String>()
            var result = [String]()
            for item in menus where item.enabled && SpeechScene.eligible(item.title) {
                let key = VoiceEndpoint.words(item.title)
                if seen.insert(key).inserted { result.append(item.title) }
            }
            return result
        }
    }

    enum Match: Equatable, Sendable {
        case answer(String)
        case menu(MenuEntry, app: String)
        case window(WindowEntry)
    }

    // Deterministic shorthand aliases only activate when the real target bundle
    // is actually installed. Never invent paths or launch unknown binaries.
    private static let knownAliases: [String: [String]] = [
        "visual studio code": ["vs code", "vscode", "code"],
        "google chrome": ["chrome"],
        "system settings": ["settings", "preferences", "system preferences"],
        "system preferences": ["settings", "preferences", "system settings"],
        "activity monitor": ["task manager"],
        "screen sharing": ["screen share"],
        "iterm": ["iterm2", "i term"],
        "iterm2": ["iterm", "i term"],
        "microsoft edge": ["edge"],
        "brave browser": ["brave"],
        "firefox": ["mozilla firefox"],
        "quicktime player": ["quicktime"],
        "sublime text": ["sublime"],
        "zoom us": ["zoom"],
        "intellij idea": ["intellij"],
        "adobe acrobat reader": ["acrobat", "pdf reader"],
    ]

    private static let genericSuffixes = [" browser", " player", " desktop", " app"]

    private static let destructiveMenuWords: Set<Substring> = [
        "quit", "shut", "restart", "logout", "log", "erase", "empty", "trash",
        "delete", "remove", "reset", "clear", "send", "submit", "buy", "purchase",
    ]

    private static let fillerWords: Set<Substring> = [
        "a", "an", "the", "my", "this", "that", "to", "for", "of", "in", "on",
        "me", "it", "please", "can", "could", "would", "you", "open", "show",
        "find", "locate", "click", "press", "select", "run", "trigger", "use",
        "go", "switch", "bring", "up", "menu", "item", "command", "button",
        "option", "window", "app", "application", "program",
    ]

    private static let appRoots = [
        "/Applications",
        "/System/Applications",
        "/System/Library/CoreServices/Applications",
    ]

    private static let cacheLock = NSLock()
    private static var cachedApps: (entries: [AppEntry], expiry: ContinuousClock.Instant)?
    private static var cachedMenus: (pid: pid_t, items: [MenuEntry], coverage: MenuCoverage, expiry: ContinuousClock.Instant)?

    static func invalidate() {
        cacheLock.withLock {
            cachedApps = nil
            cachedMenus = nil
        }
    }

    static func aliases(for displayName: String, bundleName: String? = nil) -> [String] {
        var result = [String]()
        var seen = Set<String>()
        func add(_ raw: String) {
            let norm = VoiceEndpoint.words(raw)
            guard !norm.isEmpty, seen.insert(norm).inserted else { return }
            result.append(norm)
        }
        add(displayName)
        if let bundleName { add(bundleName) }
        let base = VoiceEndpoint.words(displayName)
        if let extra = knownAliases[base] {
            for alias in extra { add(alias) }
        }
        for suffix in genericSuffixes where base.hasSuffix(suffix) {
            let trimmed = String(base.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
            if trimmed.count >= 3 { add(trimmed) }
        }
        return result
    }

    /// Walk application folders, including vendor subdirectories. Never walk
    /// into an app bundle and promote its internal helpers to launch targets.
    static func scanApps(roots: [URL], extra: [URL] = []) -> [AppEntry] {
        let fm = FileManager.default
        var urls = extra
        for root in roots {
            // macOS marks some legitimate system app symlinks hidden.
            guard let files = fm.enumerator(at:root, includingPropertiesForKeys:[.isHiddenKey,.isSymbolicLinkKey],
                                            options:[.skipsPackageDescendants]) else { continue }
            for case let url as URL in files {
                let flags = try? url.resourceValues(forKeys:[.isHiddenKey,.isSymbolicLinkKey])
                if url.lastPathComponent.hasPrefix(".") || (flags?.isHidden == true && flags?.isSymbolicLink != true) {
                    files.skipDescendants()
                    continue
                }
                guard url.pathExtension.lowercased() == "app" else { continue }
                files.skipDescendants()
                urls.append(url)
            }
        }
        var seenPaths = Set<String>()
        var entries = [AppEntry]()
        for url in urls where url.pathExtension.lowercased() == "app" {
            guard seenPaths.insert(url.resolvingSymlinksInPath().path).inserted,
                  let bundle = Bundle(url: url), let executable = bundle.executableURL,
                  fm.isExecutableFile(atPath:executable.path),
                  (bundle.object(forInfoDictionaryKey:"LSBackgroundOnly") as? Bool) != true else { continue }
            let fileName = url.deletingPathExtension().lastPathComponent
            let bundleName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            entries.append(AppEntry(
                name: fileName,
                url: url,
                bundleID: bundle.bundleIdentifier,
                aliases: aliases(for: fileName, bundleName: bundleName)
            ))
        }
        entries.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return entries
    }

    static func installedApps(now: ContinuousClock.Instant = .now) -> [AppEntry] {
        if let cached = cacheLock.withLock({ cachedApps }), now < cached.expiry {
            return cached.entries
        }
        let userApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        let entries = scanApps(roots:appRoots.map { URL(fileURLWithPath:$0) } + [userApps],
                               extra:[URL(fileURLWithPath:"/System/Library/CoreServices/Finder.app")])
        cacheLock.withLock { cachedApps = (entries, now + .seconds(30)) }
        return entries
    }

    /// Recognition can move word boundaries in a product name. Only compare
    /// whole names, and never resolve collisions by taking the first result.
    static func appMatches(_ query: String, in apps: [AppEntry]? = nil) -> [AppEntry] {
        let entries = apps ?? installedApps()
        let exact = entries.filter { $0.name.caseInsensitiveCompare(query) == .orderedSame }
        if !exact.isEmpty { return exact }
        let norm = VoiceEndpoint.words(query)
        guard !norm.isEmpty else { return [] }
        let exactNorm = entries.filter { VoiceEndpoint.words($0.name) == norm }
        if !exactNorm.isEmpty { return exactNorm }
        let aliasMatches = entries.filter { $0.aliases.contains(norm) }
        if !aliasMatches.isEmpty { return aliasMatches }
        let compact = norm.filter { $0 != " " }
        guard compact.count >= 3, query.lowercased().split(separator:" ").joined() == compact else { return [] }
        return entries.filter { entry in
            entry.aliases.contains { $0.filter { $0 != " " } == compact }
        }
    }

    static func resolveApp(_ query: String, in apps: [AppEntry]? = nil) -> AppEntry? {
        let matches = appMatches(query,in:apps)
        return matches.count == 1 ? matches[0] : nil
    }

    // Discovery only. A short spoken name with a different spelling
    // can prompt a question, never satisfy resolveApp or authorize a launch.
    static func spokenSuggestion(_ query:String, in apps:[AppEntry]? = nil) -> AppEntry? {
        func sound(_ word:String) -> String? {
            let raw = word.lowercased()
            guard (3...12).contains(raw.count), raw.allSatisfy({ $0.isASCII && $0.isLetter }),
                  let first = raw.first else { return nil }
            let consonants = raw.dropFirst().replacingOccurrences(of:"ck",with:"k")
                .replacingOccurrences(of:"x",with:"ks").replacingOccurrences(of:"c",with:"k")
                .filter { !"aeiou".contains($0) }
            return consonants.count >= 2 ? String(first) + consonants : nil
        }
        guard let key = sound(query) else { return nil }
        let entries = apps ?? installedApps()
        guard appMatches(query,in:entries).isEmpty else { return nil }
        let hits = entries.filter { abs($0.name.count-query.count) <= 2 && sound($0.name) == key }
        return hits.count == 1 ? hits.first : nil
    }

    enum AppInquiry {
        case installed(String), active(String), running, inventory

        init?(_ text: String) {
            guard SpeechChoice.eligible(text) else { return nil }
            let words = VoiceEndpoint.words(text)
            if let match = words.firstMatch(of:#/^(?:do (?:i|you) have|is) (.+?) (?:on|in) (?:the |my |your )?(?:active|running) (?:application|app|applications|apps)(?: list)?$/#) {
                self = .active(String(match.1))
            } else if let match = words.firstMatch(of:#/^(?:is|do i have) (.+?) installed(?: right now| on this mac)?$/#) {
                self = .installed(String(match.1))
            } else if words.range(of:#"^(?:what|which|list|show|how many) (?:all )?(?:installed |local )?(?:apps|applications|programs)(?: (?:are )?installed| do i have)?(?: on this mac)?$"#,options:.regularExpression) != nil {
                self = .inventory
            } else if words.range(of:#"^(?:is|are) .+ (?:running|open|active)(?: right now| on this mac)?$"#,options:.regularExpression) != nil {
                self = .running
            } else { return nil }
        }

        @MainActor func answer(_ text: String, in snapshot: Snapshot) -> String? {
            switch self {
            case .active(let query):
                let name = resolveApp(query,in:snapshot.installedApps)?.name ?? query
                guard let running = snapshot.runningApps.first(where:{ VoiceEndpoint.words($0) == VoiceEndpoint.words(name) })
                    else { return "I don’t see \(name) in the running apps." }
                return "\(running) is running."
            case .running:
                return answerRunningQuestion(VoiceEndpoint.words(text),snapshot:snapshot)
            case .inventory:
                let names = snapshot.installedApps.map(\.name)
                let more = names.count > 6 ? " and \(names.count - 6) more" : ""
                return "I found \(names.count) installed apps. " + names.prefix(6).joined(separator:", ") + more
            case .installed(let name):
                let matches = appMatches(name,in:snapshot.installedApps)
                if matches.count > 1 { return "Several installed apps match “\(name)”." }
                if let app = matches.first { return "\(app.name) is installed." }
                if let other = LocalAppIndex.shared.knownName(name) {
                    return "I found \(other) outside the standard application folders."
                }
                return "I couldn’t verify that app on this Mac."
            }
        }
    }

    /// Read all on-screen standard windows across running apps (< 2 ms).
    static func visibleWindows(frontPID: pid_t? = nil, excluding selfPID: pid_t = getpid()) -> [WindowEntry] {
        let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                             kCGNullWindowID) as? [[String: Any]] ?? []
        var result = [WindowEntry]()
        var above = [CGRect]()
        var displays = [CGDirectDisplayID](repeating:0,count:32), count:UInt32 = 0
        guard CGGetActiveDisplayList(32,&displays,&count) == .success else { return [] }
        let screens = displays.prefix(Int(count)).map(CGDisplayBounds)
        for row in raw {
            guard row[kCGWindowLayer as String] as? Int == 0,
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let ownerPID = row[kCGWindowOwnerPID as String] as? Int32,
                  ownerPID != selfPID,
                  let appName = row[kCGWindowOwnerName as String] as? String,
                  !appName.isEmpty else { continue }
            guard let rawBounds = row[kCGWindowBounds as String] as? [String:Any],
                  let bounds = CGRect(dictionaryRepresentation:rawBounds as CFDictionary) else { continue }
            let view = DesktopExposure(bounds:bounds,displays:screens,above:above)
            above.append(bounds)
            guard !view.regions.isEmpty else { continue }
            let title = (row[kCGWindowName as String] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(WindowEntry(pid: ownerPID, appName: appName, title: view.state == .visible ? title : "",
                                      isFrontmost: frontPID == ownerPID))
        }
        return result
    }

    /// Read-only enumeration of the active app's closed menu bar (AXMenuBar).
    /// Skips the Apple menu (index 0) and uses strict element/time budgets.
    static func readMenuBar(pid: pid_t, now: ContinuousClock.Instant = .now) -> ([MenuEntry], MenuCoverage) {
        if let cached = cacheLock.withLock({ cachedMenus }), cached.pid == pid, now < cached.expiry {
            return (cached.items, cached.coverage)
        }
        guard AXIsProcessTrusted() else {
            return ([], .unavailable("accessibility_required"))
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var rawBar: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &rawBar)
        guard status == .success, let rawBar, CFGetTypeID(rawBar) == AXUIElementGetTypeID() else {
            let reason = status == .attributeUnsupported || status == .noValue ? "no_menu_bar" : "ax_error_\(status.rawValue)"
            return ([], .unavailable(reason))
        }
        let bar = rawBar as! AXUIElement
        var rawTop: CFTypeRef?
        guard AXUIElementCopyAttributeValue(bar, kAXChildrenAttribute as CFString, &rawTop) == .success,
              let topItems = rawTop as? [AXUIElement] else {
            return ([], .unavailable("no_menu_children"))
        }

        let deadline = ContinuousClock.now + .milliseconds(120)
        let maxItems = 240
        var entries = [MenuEntry]()
        var truncated: String?

        func axString(_ element: AXUIElement, _ attr: String) -> String? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success else { return nil }
            return (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func axEnabled(_ element: AXUIElement) -> Bool {
            var value: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &value)
            switch err {
            case .success:
                return (value as? Bool) ?? true
            case .attributeUnsupported, .noValue:
                // Missing AXEnabled on a standard menu item is neutral (enabled).
                return true
            default:
                // Explicit AX failure/timeout must not falsely mark an item enabled.
                return false
            }
        }

        func axChildren(_ element: AXUIElement) -> [AXUIElement] {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
                  let list = value as? [AXUIElement] else { return [] }
            return list
        }

        func walkMenu(_ menu: AXUIElement, path: [String], depth: Int) {
            guard depth <= 2, truncated == nil else { return }
            for item in axChildren(menu) {
                if ContinuousClock.now >= deadline { truncated = "time_budget"; return }
                if entries.count >= maxItems { truncated = "item_budget"; return }
                let title = axString(item, kAXTitleAttribute) ?? ""
                guard !title.isEmpty, title != "-" else { continue }
                let submenus = axChildren(item)
                let nextPath = path + [title]
                if let sub = submenus.first {
                    walkMenu(sub, path: nextPath, depth: depth + 1)
                } else {
                    entries.append(MenuEntry(title: title, path: nextPath, enabled: axEnabled(item)))
                }
            }
        }

        // Skip index 0 (the Apple menu: Restart, Shut Down, Sleep, Log Out).
        for top in topItems.dropFirst() {
            if ContinuousClock.now >= deadline { truncated = "time_budget"; break }
            if entries.count >= maxItems { truncated = "item_budget"; break }
            let menuName = axString(top, kAXTitleAttribute) ?? ""
            guard !menuName.isEmpty, menuName != "Apple" else { continue }
            if let menu = axChildren(top).first {
                walkMenu(menu, path: [menuName], depth: 1)
            }
        }

        let coverage: MenuCoverage = truncated.map(MenuCoverage.partial) ?? .complete
        cacheLock.withLock { cachedMenus = (pid, entries, coverage, now + .seconds(30)) }
        return (entries, coverage)
    }

    /// Freshly walks the foreground app's AXMenuBar along `path`, verifies the
    /// target menu item is enabled and (unless explicitly user-confirmed)
    /// non-destructive, and invokes AXPress. Never touches the Apple menu.
    static func pressMenuItem(pid: pid_t, path: [String], allowConfirmed: Bool = false, beforePress: () throws -> Void = {}) throws -> String {
        guard AXIsProcessTrusted() else {
            throw VoiceFailure("Grant Accessibility access to execute menu commands.")
        }
        guard path.count >= 2, let topTitle = path.first, topTitle != "Apple",
              let leafTitle = path.last, !leafTitle.isEmpty else {
            throw VoiceFailure("Invalid menu command path.")
        }
        let candidate = MenuEntry(title: leafTitle, path: path, enabled: true)
        guard allowConfirmed || !isDestructiveMenu(candidate) else {
            throw VoiceFailure("“\(candidate.displayPath)” is a destructive menu command and won’t run automatically.")
        }
        guard let owner = NSRunningApplication(processIdentifier: pid), !owner.isTerminated,
              owner.isActive, NSWorkspace.shared.frontmostApplication == owner else {
            throw VoiceFailure("The active app changed. Nothing executed.")
        }

        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var rawBar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &rawBar) == .success,
              let rawBar, CFGetTypeID(rawBar) == AXUIElementGetTypeID() else {
            throw VoiceFailure("Couldn’t access the app’s menu bar.")
        }
        let bar = rawBar as! AXUIElement

        func axString(_ element: AXUIElement, _ attr: String) -> String? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success else { return nil }
            return (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func axChildren(_ element: AXUIElement) -> [AXUIElement] {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
                  let list = value as? [AXUIElement] else { return [] }
            return list
        }
        func axEnabled(_ element: AXUIElement) -> Bool {
            var value: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &value)
            switch err {
            case .success: return (value as? Bool) ?? true
            case .attributeUnsupported, .noValue: return true
            default: return false
            }
        }

        func matchMenuItem(_ items: [AXUIElement], title: String) -> AXUIElement? {
            if let exact = items.first(where: { axString($0, kAXTitleAttribute) == title }) {
                return exact
            }
            return items.first(where: {
                guard let candidate = axString($0, kAXTitleAttribute) else { return false }
                return candidate.localizedCaseInsensitiveCompare(title) == .orderedSame
            })
        }

        // Skip index 0 (Apple menu).
        let topItems = Array(axChildren(bar).dropFirst())
        guard let topItem = matchMenuItem(topItems, title: topTitle),
              var currentMenu = axChildren(topItem).first else {
            throw VoiceFailure("Menu “\(topTitle)” is no longer available.")
        }
        var target: AXUIElement?
        for (idx, step) in path.dropFirst().enumerated() {
            let isLast = idx == path.count - 2
            guard let match = matchMenuItem(axChildren(currentMenu), title: step) else {
                throw VoiceFailure("Menu item “\(candidate.displayPath)” is no longer available.")
            }
            if isLast {
                target = match
            } else {
                guard let submenu = axChildren(match).first else {
                    throw VoiceFailure("Submenu “\(step)” is no longer available.")
                }
                currentMenu = submenu
            }
        }
        guard let leaf = target else {
            throw VoiceFailure("Menu item “\(candidate.displayPath)” could not be resolved.")
        }
        guard axEnabled(leaf) else {
            throw VoiceFailure("“\(candidate.displayPath)” is currently disabled.")
        }
        guard owner.isActive, NSWorkspace.shared.frontmostApplication == owner else {
            throw VoiceFailure("The active app changed. Nothing executed.")
        }
        try beforePress()
        try Task.checkCancellation()
        guard owner.isActive, NSWorkspace.shared.frontmostApplication == owner else {
            throw VoiceFailure("The active app changed. Nothing executed.")
        }
        let status = AXUIElementPerformAction(leaf, kAXPressAction as CFString)
        invalidate()
        guard status == .success else {
            throw VoiceFailure("Couldn’t press menu item “\(candidate.displayPath)” (AX error \(status.rawValue)).")
        }
        return "Executed “\(candidate.displayPath)”."
    }

    @MainActor
    static func captureLive(includeMenus: Bool = true) async -> Snapshot {
        let front = VoiceActions.foregroundApplication()
        let frontPID = front?.processIdentifier
        let frontName = front?.localizedName
        let running = NSWorkspace.shared.runningApplications
            .filter { !$0.isTerminated && $0.activationPolicy == .regular && $0.processIdentifier != getpid() }
            .compactMap(\.localizedName)
            .sorted()
        return await Task.detached(priority: .userInitiated) {
            let apps = installedApps()
            let tools = SpeechScene.terminalTools()
            let windows = visibleWindows(frontPID: frontPID)
            let (menus, coverage): ([MenuEntry], MenuCoverage) = {
                guard includeMenus, let frontPID else { return ([], .unavailable("no_front_app")) }
                return readMenuBar(pid: frontPID)
            }()
            return Snapshot(frontApp: frontName, frontPID: frontPID, installedApps: apps,
                            runningApps: running, terminalTools: tools, windows: windows,
                            menus: menus, menuCoverage: coverage)
        }.value
    }

    /// Directory-aware Hop-1 read-only resolution. Handles:
    /// 1. Desktop-state questions ("Is MacTop running?", "What windows are open?", "Where is …?")
    /// 2. Active app Menu Bar lookup ("Export as PDF", "Zoom in", "New private window")
    /// 3. Cross-app visible window lookup ("Find the Research window")
    /// Never executes an action, never intercepts negations or Pi dictation.
    static func resolve(_ text: String, in snapshot: Snapshot) -> Match? {
        guard VoiceCommand.usableText(text), !VoiceCommand.isDictation(text),
              !VoiceCommand.isMute(text) else { return nil }
        let normalized = VoiceEndpoint.words(text)
        let wordList = normalized.split(separator: " ")
        let words = Set(wordList)
        guard !words.isEmpty else { return nil }
        let negations: Set<Substring> = ["not", "no", "never", "don", "dont", "without", "avoid", "cancel", "stop", "except"]
        guard words.isDisjoint(with: negations) else { return nil }

        // 1a. "What windows are open?" / "List open windows" / "What apps are running?"
        if let inventory = answerInventoryQuestion(normalized, words: words, snapshot: snapshot) {
            return .answer(inventory)
        }

        // 1b. "Is <name> running?" / "Is <name> open?"
        if let runningAnswer = answerRunningQuestion(normalized, snapshot: snapshot) {
            return .answer(runningAnswer)
        }

        // 1c. "Where is <name>?" / "Find <name> window"
        if let located = answerLocateQuestion(normalized, snapshot: snapshot) {
            return located
        }

        // 2. Active app Menu Bar match (Hop 1 read-only discovery).
        if let frontApp = snapshot.frontApp, let menu = matchMenu(normalized, in: snapshot.menus) {
            return .menu(menu, app: frontApp)
        }

        // 3. Cross-app visible window match when user explicitly references a window title.
        if let win = matchWindow(normalized, in: snapshot.windows) {
            return .window(win)
        }

        return nil
    }

    private static func answerInventoryQuestion(_ normalized: String, words: Set<Substring>, snapshot: Snapshot) -> String? {
        let asksWindows = (words.contains("windows") || words.contains("window")) &&
            !words.isDisjoint(with: ["what", "which", "list", "show", "open", "visible", "many"]) &&
            !words.contains("tab") && !words.contains("tabs") && !words.contains("new")
        if asksWindows,
           normalized.range(of: #"\b(?:what|which|list|how many|show(?: me)?(?: all| the)?)(?: open| visible)? windows?\b"#, options: .regularExpression) != nil {
            let titled = snapshot.windows.filter { !$0.title.isEmpty }
            let items = titled.isEmpty ? snapshot.windows : titled
            guard !items.isEmpty else { return "No visible application windows found." }
            let count = items.count
            let sample = items.prefix(5).map { w in
                w.title.isEmpty ? w.appName : "\(w.appName): \(w.title)"
            }.joined(separator: "; ")
            let suffix = count > 5 ? " (+\(count - 5) more)" : ""
            return "\(count) visible \(count == 1 ? "window" : "windows"): \(sample)\(suffix)."
        }

        let asksApps = !words.isDisjoint(with: ["apps", "applications", "programs"]) &&
            !words.isDisjoint(with: ["what", "which", "list", "running", "open", "many"])
        if asksApps {
            guard !snapshot.runningApps.isEmpty else { return "No regular apps are running." }
            let count = snapshot.runningApps.count
            let sample = snapshot.runningApps.prefix(6).joined(separator: ", ")
            let suffix = count > 6 ? " (+\(count - 6) more)" : ""
            let toolNote = snapshot.terminalTools.isEmpty ? "" :
                " Terminal tools: " + snapshot.terminalTools.prefix(4).joined(separator: ", ") + "."
            return "\(count) running \(count == 1 ? "app" : "apps"): \(sample)\(suffix).\(toolNote)"
        }
        return nil
    }

    private static func answerRunningQuestion(_ normalized: String, snapshot: Snapshot) -> String? {
        guard let match = normalized.firstMatch(of: #/^(?:is|are) (?:the )?(.+?) (?:currently )?(?:running|open|active)(?: right now| on this mac)?$/#) else {
            return nil
        }
        let target = String(match.1).trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty, !["it", "that", "this", "there", "anything"].contains(target),
              !target.contains("tab") else { return nil }

        // Check foreground terminal tools (e.g., "MacTop" -> "mactop").
        if let tool = snapshot.terminalTools.first(where: { VoiceEndpoint.words($0) == target }) {
            return "Yes, \(tool) is running in a terminal."
        }
        // Check running GUI apps (exact or via installed app aliases).
        let resolvedApp = resolveApp(target, in: snapshot.installedApps)
        let runningMatch = snapshot.runningApps.first { name in
            VoiceEndpoint.words(name) == target ||
            (resolvedApp != nil && VoiceEndpoint.words(name) == VoiceEndpoint.words(resolvedApp!.name))
        }
        if let runningMatch {
            let winCount = snapshot.windows.filter { $0.appName.caseInsensitiveCompare(runningMatch) == .orderedSame }.count
            let detail = winCount > 0 ? " (\(winCount) visible \(winCount == 1 ? "window" : "windows"))" : ""
            return "Yes, \(runningMatch) is running\(detail)."
        }
        if let resolvedApp {
            return "No, \(resolvedApp.name) is installed but not currently running."
        }
        // Check window titles as a fallback.
        if let win = snapshot.windows.first(where: { VoiceEndpoint.words($0.title).contains(target) }) {
            return "Found window “\(win.title)” in \(win.appName)."
        }
        return "No running app or terminal tool matched “\(target)”."
    }

    private static func answerLocateQuestion(_ normalized: String, snapshot: Snapshot) -> Match? {
        guard let match = normalized.firstMatch(of: #/^(?:where is|find|locate|which window has)(?: the| my)? (.+?)(?: window| app| application)?$/#) else {
            return nil
        }
        let target = String(match.1).trimmingCharacters(in: .whitespaces)
        guard target.count >= 2, !target.contains("tab") else { return nil }

        if let tool = snapshot.terminalTools.first(where: { VoiceEndpoint.words($0) == target }) {
            return .answer("\(tool) is running in a terminal.")
        }
        if let win = matchWindow(target, in: snapshot.windows) {
            return .window(win)
        }
        if let app = resolveApp(target, in: snapshot.installedApps) {
            if snapshot.runningApps.contains(where: { $0.caseInsensitiveCompare(app.name) == .orderedSame }) {
                return .answer("\(app.name) is running. Say “Open \(app.name)” to bring it forward.")
            }
            return .answer("\(app.name) is installed (not running). Say “Open \(app.name)” to launch it.")
        }
        return nil
    }

    private static let leadingMenuPrefix = #/^(?:(?:please|can you|could you|would you|click|press|select|open|run|trigger|use|choose|hit|tap|the|a|an) )+/#

    static func matchMenu(_ normalizedRequest: String, in menus: [MenuEntry]) -> MenuEntry? {
        let enabled = menus.filter(\.enabled)
        guard !enabled.isEmpty else { return nil }
        let trimmed = normalizedRequest.replacing(leadingMenuPrefix, with: "")
            .replacingOccurrences(of: #" (?:menu|item|command|button|option|please)$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }

        // 1. Exact normalized title match (preserving directional words like "in", "out", "up", "on").
        for candidateQuery in [normalizedRequest, trimmed] {
            let exact = enabled.filter { VoiceEndpoint.words($0.title) == candidateQuery }
            if exact.count == 1, !isDestructiveMenu(exact[0]) { return exact[0] }
        }

        // 2. Content-word subset match requiring >= 2 words (never dropping directional words).
        let drop: Set<Substring> = ["a", "an", "the", "my", "this", "that", "please", "menu", "item", "command", "button", "option"]
        let queryTokens = trimmed.split(separator: " ").filter { !drop.contains($0) }
        guard queryTokens.count >= 2 else { return nil }
        let qSet = Set(queryTokens)
        let candidates = enabled.filter { item in
            guard !isDestructiveMenu(item) else { return false }
            let titleWords = Set(VoiceEndpoint.words(item.title).split(separator: " "))
            let pathWords = Set(VoiceEndpoint.words(item.path.joined(separator: " ")).split(separator: " "))
            return qSet.isSubset(of: titleWords) || (qSet.isSubset(of: pathWords) && !qSet.isDisjoint(with: titleWords))
        }
        if candidates.count == 1 { return candidates[0] }
        let tight = candidates.filter { Set(VoiceEndpoint.words($0.title).split(separator: " ")) == qSet }
        return tight.count == 1 ? tight[0] : nil
    }

    static func isDestructiveMenu(_ item: MenuEntry) -> Bool {
        let norm = VoiceEndpoint.words(item.title)
        let words = Set(norm.split(separator: " "))
        if !words.isDisjoint(with: destructiveMenuWords) { return true }
        return norm.contains("close all") || norm.contains("close other")
    }

    static func matchWindow(_ normalizedQuery: String, in windows: [WindowEntry]) -> WindowEntry? {
        let queryTokens = normalizedQuery.split(separator: " ").filter { !fillerWords.contains($0) }
        guard !queryTokens.isEmpty else { return nil }
        let query = queryTokens.joined(separator: " ")
        guard query.count >= 3 else { return nil }

        // Exact normalized title match first.
        let exact = windows.filter { !$0.title.isEmpty && VoiceEndpoint.words($0.title) == query }
        if exact.count == 1 { return exact[0] }

        // Token-contained match requiring at least one distinctive word (>= 4 chars) or >= 2 words.
        guard queryTokens.count >= 2 || query.count >= 5 else { return nil }
        let qSet = Set(queryTokens)
        let matches = windows.filter { win in
            guard !win.title.isEmpty else { return false }
            let wWords = Set(VoiceEndpoint.words(win.title + " " + win.appName).split(separator: " "))
            let tWords = Set(VoiceEndpoint.words(win.title).split(separator: " "))
            return qSet.isSubset(of: wWords) && !qSet.isDisjoint(with: tWords)
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// Actionable failure summary explaining what surfaces were actually checked.
    static func diagnosticSummary(in snapshot: Snapshot) -> String {
        var parts = [String]()
        if let app = snapshot.frontApp {
            let menuInfo: String
            switch snapshot.menuCoverage {
            case .complete: menuInfo = "\(snapshot.menus.filter(\.enabled).count) menu items"
            case .partial(let why): menuInfo = "\(snapshot.menus.filter(\.enabled).count) menu items (partial: \(why))"
            case .unavailable(let why): menuInfo = "menus unavailable (\(why))"
            }
            parts.append("\(app) (\(menuInfo))")
        }
        if !snapshot.windows.isEmpty {
            parts.append("\(snapshot.windows.count) open \(snapshot.windows.count == 1 ? "window" : "windows")")
        }
        guard !parts.isEmpty else {
            return "No matching action. Name a visible tab, window, menu command or installed app."
        }
        return "No matching action. Checked " + parts.joined(separator: " and ") + ". Name a visible control, menu command, window or app."
    }
}
