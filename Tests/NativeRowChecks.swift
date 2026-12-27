import AppKit

private final class RowApp: NSApplication {
    var fixture: NSWindow?
    override func accessibilityFocusedWindow() -> Any? { fixture }
}

@main @MainActor
struct NativeRowChecks {
    private final class DataSource: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var names = ["Inbox","Drafts","Archive"]
        var editable = false
        func numberOfRows(in tableView: NSTableView) -> Int { names.count }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let cell = NSTableCellView()
            let text = editable && row == 1 ? NSTextField(string:names[row]) : NSTextField(labelWithString:names[row])
            cell.addSubview(text)
            cell.textField = text
            return cell
        }
    }
    private static let source = DataSource()
    static func main() throws {
        let app = RowApp.shared as! RowApp
        app.setActivationPolicy(.accessory)
        if CommandLine.arguments.last == "--fixture" {
            app.finishLaunching()
            let win = NSWindow(contentRect:NSRect(x:120,y:120,width:240,height:140),styleMask:[.titled],
                               backing:.buffered,defer:false)
            win.title = "Native row fixture"
            win.ignoresMouseEvents = true
            let view = NSScrollView(frame:win.contentView!.bounds)
            let table = NSTableView(frame:view.bounds)
            table.addTableColumn(NSTableColumn(identifier:.init("Folder")))
            table.tableColumns[0].width = 215
            table.headerView = nil
            table.delegate = source
            table.dataSource = source
            view.documentView = table
            win.contentView = view
            app.fixture = win
            let cover = NSWindow(contentRect:win.frame,styleMask:.borderless,backing:.buffered,defer:false)
            cover.ignoresMouseEvents = true
            cover.backgroundColor = .windowBackgroundColor
            cover.animationBehavior = .none
            win.orderFrontRegardless()
            table.reloadData()
            table.selectRowIndexes([0],byExtendingSelection:false)
            DispatchQueue.global().async {
                while let command = readLine() {
                    DispatchQueue.main.async {
                        switch command {
                        case "cover": cover.orderFrontRegardless()
                        case "uncover": cover.orderOut(nil)
                        case "rename","duplicate":
                            source.names[1] = command == "rename" ? "New" : "Archive"
                            table.reloadData()
                            table.selectRowIndexes([0],byExtendingSelection:false)
                        case "disable": table.isEnabled = false
                        case "document": win.title = "Different document"
                        case "editable":
                            source.editable = true
                            table.reloadData()
                            table.selectRowIndexes([0],byExtendingSelection:false)
                        case "web":
                            let wrapper = NSView(frame:view.frame)
                            wrapper.setAccessibilityElement(true)
                            wrapper.setAccessibilityRole(.init(rawValue:"AXWebArea"))
                            win.contentView = wrapper
                            wrapper.addSubview(view)
                        case "reset":
                            table.isEnabled = true
                            source.editable = false
                            source.names[1] = "Drafts"
                            table.reloadData()
                            table.selectRowIndexes([0],byExtendingSelection:false)
                        case "other": table.selectRowIndexes([2],byExtendingSelection:false)
                        default: break
                        }
                        FileHandle.standardOutput.write(Data([UInt8(table.selectedRow + 1)]))
                    }
                }
                exit(0)
            }
            DispatchQueue.main.asyncAfter(deadline:.now() + 15) { exit(0) }
            RunLoop.main.run()
            return
        }
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = Bundle.main.executableURL
        child.arguments = ["--fixture"]
        child.standardInput = input
        child.standardOutput = output
        let before = NSWorkspace.shared.frontmostApplication
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let pid = child.processIdentifier
        func change(_ command: String, selected: UInt8) {
            input.fileHandleForWriting.write(Data((command+"\n").utf8))
            let value = output.fileHandleForReading.readData(ofLength:1).first
            guard value == selected else {
                print("Unexpected selection after",command,"expected",selected,"actual",value as Any)
                exit(1)
            }
        }
        change("ready",selected:1)
        Thread.sleep(forTimeInterval:0.15)
        func snapshot() throws -> AgentPointer.NativeRowReference {
            let result = try AgentPointer.focusedLocalControls(pid:pid)
            guard result.rows.count == 2, result.labels.contains("Drafts"), result.roles["Drafts"] == "AXRow",
                  let choice = result.rows["Drafts"] else { print("Missing row references"); exit(1) }
            return choice
        }
        func blocked(_ choice: AgentPointer.NativeRowReference) throws {
            do {
                _ = try AgentPointer.selectFixtureRow(in:child,expected:choice,isCurrent:{ true })
                preconditionFailure("Stale row accepted")
            } catch AgentPointer.Failure.actionUnavailable {}
        }
        let choice = try snapshot()
        change("cover",selected:1)
        Thread.sleep(forTimeInterval:0.1)
        let covered = try AgentPointer.focusedLocalControls(pid:pid)
        let hidden = try AgentPointer.focusedControlScan(pid:pid)
        precondition(covered.rows.isEmpty && hidden.labels.isEmpty && hidden.reasons.contains(.notInView))
        try blocked(choice)
        change("uncover",selected:1)
        Thread.sleep(forTimeInterval:0.1)
        _ = try snapshot()
        print("Covered controls unavailable, stale selection blocked, new scan recovered")
        let http = try AgentPointer.focusedControlNames(pid:pid)
        precondition(!http.labels.contains("Drafts"))
        do {
            _ = try AgentPointer.selectNativeRow(pid:pid,expected:choice,isCurrent:{ true })
            preconditionFailure("Inactive window accepted")
        } catch AgentPointer.Failure.actionUnavailable {}
        do {
            _ = try AgentPointer.selectFixtureRow(in:child,expected:choice,isCurrent:{ false })
            preconditionFailure("Cancelled selection accepted")
        } catch AgentPointer.Failure.stopped {}
        change("check",selected:1)
        let ordered = try AgentPointer.orderedRows(pid:pid)
        guard let second = ordered["Row 2"], second.oldLabel == "Row 1", second.count == 3 else { exit(1) }
        let back = try AgentPointer.selectFixtureRow(in:child,expected:second,isCurrent:{ true })
        change("check",selected:2)
        _ = try AgentPointer.selectFixtureRow(in:child,expected:back,isCurrent:{ true })
        change("check",selected:1)
        print("Ordered native row selection and restoration passed")
        let inverse = try AgentPointer.selectFixtureRow(in:child,expected:choice,isCurrent:{ true })
        change("check",selected:2)
        try blocked(choice)
        precondition(inverse.title == "Inbox")
        _ = try AgentPointer.selectFixtureRow(in:child,expected:inverse,isCurrent:{ true })
        change("check",selected:1)
        for command in ["rename","duplicate","disable","other","document","editable","web"] {
            change("reset",selected:1)
            let original = try snapshot()
            let expected: UInt8 = command == "other" ? 3 : 1
            change(command,selected:expected)
            try blocked(original)
            change("check",selected:expected)
            if ["duplicate","disable","editable","web"].contains(command) {
                let stale = try AgentPointer.focusedLocalControls(pid:pid)
                precondition(stale.rows.isEmpty)
                if command == "editable" { precondition(!stale.labels.contains("Drafts")) }
            }
        }
        print("Isolated native selection, inverse, cancellation, app focus, document change, label drift, duplicates, disabled state, selection drift, editable fields and web exclusion passed.")
        precondition(NSWorkspace.shared.frontmostApplication == before)
    }
}
