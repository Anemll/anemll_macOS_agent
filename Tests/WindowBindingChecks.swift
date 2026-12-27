import Foundation

/// Pure snapshot fixtures. No AX requests, window creation, or live pointer access.
@main
struct WindowBindingChecks {
    typealias Frame = WindowBinding.Frame
    typealias Surface = WindowBinding.Surface
    static let bounds = CGRect(x: -1080, y: 60, width: 920, height: 780)

    static func frame(_ title: String?, dx: CGFloat = 0) -> Frame {
        Frame(bounds: bounds.offsetBy(dx: dx, dy: 0), title: title)
    }

    static func surface(_ id: UInt32, _ title: String?, pid: pid_t = 7, dx: CGFloat = 0) -> Surface {
        Surface(key: .init(id: id, pid: pid), frame: frame(title, dx: dx))
    }

    static func main() {
        let left = frame("Research")
        let right = frame("Pricing")
        let first = surface(100, "Research"), second = surface(101, "Pricing")
        let duplicate = surface(102, "Research")

        precondition(WindowBinding.isCurrent(first, among: [first]))
        precondition(!WindowBinding.isCurrent(first, among: []))
        precondition(!WindowBinding.isCurrent(first, among: [surface(100, "Research", pid: 8)]))
        precondition(!WindowBinding.isCurrent(first, among: [surface(100, "Changed")]))
        precondition(!WindowBinding.isCurrent(first, among: [surface(100, "Research", dx: 1)]))
        precondition(WindowBinding.isCurrent(first, among: [first,surface(103, "Research", pid: 8)]))
        precondition(!WindowBinding.isCurrent(first, among: [first,surface(104, "Near", dx: 3)]))
        precondition(!WindowBinding.isCurrent(first, among: [first,second]))

        // AX focus is independent of CG stacking order. Untitled or uncertain
        // visual attachments must leave a focused tab read without a cursor.
        precondition(WindowBinding.attachment(to: left, among: [], inventory: nil) == nil)
        precondition(WindowBinding.attachment(to: left, among: [second], inventory: nil) == nil)
        precondition(WindowBinding.attachment(to: left, among: [first], inventory: nil) == first.key)
        for stack in [[first,second],[second,first]] {
            precondition(WindowBinding.attachment(to: left, among: stack, inventory: nil) == nil)
            precondition(WindowBinding.attachment(to: left, among: stack, inventory: [left]) == nil)
            precondition(WindowBinding.attachment(to: left, among: stack, inventory: [left,left]) == nil)
            precondition(WindowBinding.attachment(to: left, among: stack, inventory: [right,left]) == first.key)
            precondition(WindowBinding.attachment(to: right, among: stack, inventory: [left,right]) == second.key)
            precondition(WindowBinding.otherIndex(focused: 1, roots: [right,left], surfaces: stack) == 0)
        }
        let same = [first,duplicate]
        precondition(WindowBinding.otherIndex(focused: 0, roots: [left,left], surfaces: same) == 1)
        precondition(WindowBinding.attachment(to: left, among: same, inventory: [left,left]) == nil)
        precondition(WindowBinding.attachment(to: left, among: same, inventory: [left,right]) == nil)
        precondition(WindowBinding.attachment(to: left, among: [first], inventory: [left,left]) == nil)
        precondition(WindowBinding.attachment(to: frame(nil), among: [surface(1,nil),surface(2,nil)],
                                              inventory: [frame(nil),frame(nil)]) == nil)

        // A missing, extra, minimized/off-Space, or unrelated window never
        // becomes the other window through list position or label matching.
        for stack in [[first],[first,first],[first,second,duplicate],[first,surface(101,"Pricing",pid:8)],
                      [first,surface(101,"Pricing",dx:42)],[first,surface(101,"Other")]] {
            precondition(WindowBinding.otherIndex(focused: 0, roots: [left,right], surfaces: stack) == nil)
        }
        precondition(WindowBinding.otherIndex(focused: 0, roots: [left,right,left], surfaces: same) == nil)
        precondition(WindowBinding.otherIndex(focused: 2, roots: [left,left], surfaces: same) == nil)
        precondition(WindowBinding.otherIndex(focused: 1, roots: [left,frame("Pricing",dx:80)],
                                              surfaces: [surface(101,"Pricing",dx:80),first]) == 0)

        let ids: [String?] = ["tab-5","row","row",nil,"","tab-3"]
        let retained: [String?] = ["tab-5",nil,nil,nil,nil,"tab-3"]
        precondition(WindowBinding.uniqueIdentifiers(ids, partial: false) == retained)
        precondition(WindowBinding.uniqueIdentifiers(Array(ids.reversed()), partial: false) == retained.reversed())
        precondition(WindowBinding.uniqueIdentifiers(ids, partial: true).allSatisfy { $0 == nil })
        print("Window binding checks passed.")
    }
}
