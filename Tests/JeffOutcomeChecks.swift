// Offline Phase 2. Check one narrow contract for same-window navigation.
// "Reveal <named control> in <container>" requires a new, unique, fully
// observed match. It cannot be proved by a generic screen change.
import Foundation

@main @MainActor
struct JeffOutcomeChecks {
    typealias View = AgentWorldSnapshot
    typealias Control = View.ControlItem
    struct Reveal {
        let label: String
        let container: String
        let role: String

        func matches(_ view: View) -> [Control] {
            view.controls.filter { $0.label == label && $0.container == container && $0.role == role }
        }

        func proved(before: View, after: View) -> Bool {
            guard before.frontPID != nil, before.frontPID == after.frontPID,
                  before.frontWindowID != nil, before.frontWindowID == after.frontWindowID,
                  before.spaceEpoch == after.spaceEpoch, before.sceneRevision == after.sceneRevision,
                  !before.axPartial, !after.axPartial,
                  before.environment.readability == "readable", after.environment.readability == "readable",
                  !before.environment.hasSheetOrDialog, !after.environment.hasSheetOrDialog,
                  let a = before.observationRevision, let b = after.observationRevision, b > a,
                  matches(before).isEmpty else { return false }
            return matches(after).count == 1
        }
    }

    static func main() {
        let call = AgentToolCall.click(target:"Library", controlID:"c1")
        let contract = Reveal(label:"Track 1", container:"timeline", role:"AXButton")
        let expect = AgentExpectedOutcome(kind:.controlVisible, target:contract.label)
        let start = Control(id:"c1",label:"Library",role:"AXButton")
        let match = Control(id:"c2",label:contract.label,role:contract.role,container:contract.container)
        var initial = View(frontApp:"Studio",frontWindow:"Work",tabs:[],controls:[start],
                           runningApps:[], installedApps:[], frontPID:21,frontWindowID:91,sceneRevision:7)
        initial.observationRevision = 9
        initial.spaceEpoch = 2
        var fresh = initial
        fresh.observationRevision = 10
        fresh.controls.append(match)
        var checks = 0, acceptedWithoutProof = 0, genericWithoutProof = 0
        func trial(_ name: String, from: View, to: View, expected: Bool) {
            let stock = VoiceAgentLoop.verifyOutcome(call:call,expect:expect,before:from,after:to,stepDone:true).verified
            let changed = VoiceAgentLoop.verifyOutcome(call:call,expect:.none,before:from,after:to,stepDone:true).verified
            let proof = contract.proved(before:from,after:to)
            precondition(proof == expected, name)
            if !expected && stock { acceptedWithoutProof += 1 }
            if !expected && changed { genericWithoutProof += 1 }
            checks += 1
            print("\(name) visible=\(stock) change=\(changed) reveal=\(proof)")
        }
        trial("revealed",from:initial,to:fresh,expected:true)
        var prior = fresh
        prior.observationRevision = 9
        trial("already_visible",from:prior,to:fresh,expected:false)
        func negative(_ name: String, _ edit: (inout View) -> Void) {
            var after = fresh
            edit(&after)
            trial(name,from:initial,to:after,expected:false)
        }
        negative("unchanged") { $0.controls = [start] }
        negative("unrelated_title") { $0.controls = [start]; $0.frontWindow = "Update" }
        negative("similar_name") { $0.controls[1] = .init(id:"c2",label:"Track 12",role:"AXButton",container:"timeline") }
        negative("wrong_region") { $0.controls[1] = .init(id:"c2",label:"Track 1",role:"AXButton",container:"sidebar") }
        negative("wrong_role") { $0.controls[1] = .init(id:"c2",label:"Track 1",role:"AXStaticText",container:"timeline") }
        negative("ambiguous") { $0.controls.append(.init(id:"c3",label:"Track 1",role:"AXButton",container:"timeline")) }
        negative("wrong_owner") { $0.frontPID = 22 }
        negative("wrong_window") { $0.frontWindowID = 92 }
        negative("different_space") { $0.spaceEpoch += 1 }
        negative("old_revision") { $0.observationRevision = 9 }
        negative("partial") { $0.axPartial = true }
        print("trials=\(checks) insufficient_proof_visible=\(acceptedWithoutProof) insufficient_proof_change=\(genericWithoutProof)")
    }
}
