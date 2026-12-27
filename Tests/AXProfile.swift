import AppKit
import ApplicationServices

/// Structure-only Accessibility profile of each running app's focused window.
/// Prints roles and counts, never titles, values or URLs. It mirrors the gates
/// in AgentPointer.scanTabs and visibleControls so a refusal can be explained.
/// Needs Accessibility permission for the process that runs it.
@main
struct AXProfile {
    static func value(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
    }
    static func names(_ e: AXUIElement) -> Set<String> {
        var v: CFArray?
        return AXUIElementCopyAttributeNames(e, &v) == .success ? Set(v as? [String] ?? []) : []
    }
    static func role(_ e: AXUIElement) -> String { value(e, kAXRoleAttribute) as? String ?? "?" }

    static func main() {
        guard AXIsProcessTrusted() else { print("No Accessibility permission for this process."); exit(2) }
        let only = CommandLine.arguments.dropFirst().first
        // Same sets as the host. Keep in step with AgentPointer.swift.
        let tabContainers: Set<String> = ["AXWindow","AXGroup","AXOpaqueProviderGroup","AXSplitGroup",
                                          "AXTabGroup","AXToolbar","AXTabBar","AXScrollArea"]
        let controlRoles: Set<String> = ["AXButton","AXLink","AXRadioButton","AXCheckBox","AXPopUpButton",
            "AXMenuButton","AXTextField","AXTextArea","AXComboBox","AXSlider","AXHeading",
            "AXDisclosureTriangle","AXTab","AXSwitch"]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let name = app.localizedName, only == nil || only == name else { continue }
            let ax = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(ax, 0.3)
            guard let raw = value(ax, kAXFocusedWindowAttribute) else { print("\n\(name): no focused window"); continue }
            let window = raw as! AXUIElement
            var roles: [String:Int] = [:], labelled = 0, unlabelled = 0, helpOnly = 0, titleElement = 0
            var tabs: [(parent: String, role: String, attrs: Set<String>, path: [String], hasTitle: Bool, valueType: String)] = []
            var skippedForTabs: [String:Int] = [:]          // roles holding tabs that scanTabs would not enter
            var pending: [(AXUIElement, [String])] = [(window, [])], index = 0
            while index < pending.count && index < 4000 {
                let (e, path) = pending[index]; index += 1
                AXUIElementSetMessagingTimeout(e, 0.2)
                let r = role(e), sub = value(e, kAXSubroleAttribute) as? String
                roles[r, default: 0] += 1
                let title = value(e, kAXTitleAttribute) as? String ?? "", desc = value(e, kAXDescriptionAttribute) as? String ?? ""
                if sub == "AXTabButton" || r == "AXTab" {
                    let v = value(e, kAXValueAttribute)
                    let type = v == nil ? "none" : (v as? NSNumber != nil ? "number" : CFGetTypeID(v!) == AXUIElementGetTypeID() ? "element" : "other")
                    tabs.append((path.last ?? "?", r + "/" + (sub ?? "-"), names(e), path, !title.isEmpty, type))
                    for p in path where !tabContainers.contains(p) { skippedForTabs[p, default: 0] += 1 }
                } else if controlRoles.contains(r) {
                    if !title.isEmpty || !desc.isEmpty { labelled += 1 }
                    else {
                        unlabelled += 1
                        if !((value(e, kAXHelpAttribute) as? String) ?? "").isEmpty { helpOnly += 1 }
                        if value(e, kAXTitleUIElementAttribute) != nil { titleElement += 1 }
                    }
                }
                if r == "AXWebArea" { continue }             // never walk page content here
                for child in (value(e, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(200) { pending.append((child, path + [r])) }
            }
            print("\n\(name): \(index) elements" + (index < pending.count ? " (truncated)" : ""))
            let seen = roles.filter { controlRoles.contains($0.key) }.values.reduce(0, +)
            let unseen = roles.filter { ["AXRow","AXCell","AXStaticText","AXMenuItem","AXImage","AXOutline","AXList","AXTable"].contains($0.key) }
            print("  controls the host can list: \(seen) · labelled \(labelled) · unlabelled \(unlabelled) (AXHelp only \(helpOnly), AXTitleUIElement \(titleElement))")
            print("  roles the host does not list:", unseen.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
            guard !tabs.isEmpty else { print("  tabs: none found"); continue }
            let t = tabs[0]
            print("  tabs: \(tabs.count) · role \(t.role) · parent \(t.parent) · depth \(t.path.count)")
            print("    path:", t.path.joined(separator: " > "))
            print("    AXEnabled advertised: \(t.attrs.contains(kAXEnabledAttribute)) · AXSelected: \(t.attrs.contains(kAXSelectedAttribute)) · AXValue type: \(t.valueType) · name in AXTitle: \(t.hasTitle)")
            print("    ancestors scanTabs will not enter:", skippedForTabs.isEmpty ? "none" : skippedForTabs.keys.sorted().joined(separator: ", "))
        }
    }
}
