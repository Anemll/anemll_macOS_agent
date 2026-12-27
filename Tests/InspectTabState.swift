import AppKit

/// Optional, local read-only check. Report only positions that match supplied
/// labels. Do not print page titles or URLs, change focus or perform actions.
@main
struct InspectTabState {
    @MainActor static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard let bundleID = arguments.first,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier:bundleID).first else {
            print("Specify the bundle identifier of a running app, then optional title fragments.")
            exit(2)
        }
        do {
            let start = ContinuousClock.now
            let snapshot = try AgentPointer.observeTabs(pid:app.processIdentifier)
            let tabs = snapshot.tabs
            let selected = tabs.indices.filter { tabs[$0].selected }
            print("AX tabs",tabs.count,"partial",snapshot.partial,"selected positions",selected.map { $0+1 },
                  "duration",start.duration(to:.now))
            for (number,query) in arguments.dropFirst().enumerated() {
                let matches = tabs.indices.filter { tabs[$0].title.localizedCaseInsensitiveContains(query) }
                print("Query",number+1,"positions",matches.map { $0+1 },
                      "eligible for native confirmation",matches.filter(snapshot.canSelectNativeTab).map { $0+1 })
            }
        } catch {
            print("Unable to inspect the focused window. Check Accessibility and the app's visible tabs.")
            exit(1)
        }
    }
}
