import SwiftUI

@MainActor func until(_ step: String, _ seconds: Double = 12, _ met: () -> Bool) {
    let start = Date()
    while !met() {
        if Date().timeIntervalSince(start) > seconds {
            print("FAILED \(step). Problem: \(model.screen.problem)\nFirst responder: \(String(describing: window.firstResponder))\nTerminal: \(terminalText().suffix(400))")
            model.close()
            exit(1)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
    }
    print("\(step): \(Int(Date().timeIntervalSince(start) * 1000)) ms")
}

@MainActor func container(_ name: String) -> Container? { model.screen.containers.first { $0.name == name } }

@MainActor func views<T: NSView>(_ type: T.Type, in view: NSView? = window.contentView) -> [T] {
    guard let view else { return [] }
    return (view as? T).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
}

@MainActor func terminalText() -> String {
    func search(_ view: NSView) -> String? {
        if view.accessibilityLabel() == "Terminal", let text = view.accessibilityValue() as? String { return text }
        return view.subviews.lazy.compactMap(search).first
    }
    return window.contentView.flatMap(search) ?? ""
}

@MainActor func press(_ text: String) {
    for character in text {
        let key = character == "\n" ? "\r" : String(character)
        let code: UInt16 = character == "\n" ? 36 : 0
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code) else { continue }
            window.sendEvent(event)
        }
    }
}

NSApplication.shared.setActivationPolicy(.accessory)
guard let core = Core() else { fatalError("The core did not start") }
let model = Model(core: core)
model.send(.focus(on: true))
let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 960, height: 640), styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
window.isReleasedWhenClosed = false
window.contentViewController = NSHostingController(rootView: Root().environment(model))
window.setContentSize(NSSize(width: 960, height: 640))
window.orderFront(nil)

until("containers listed") { container("shop-web-1")?.running == true && container("shop-db-1")?.running == true }
let web = container("shop-web-1")!.id
let db = container("shop-db-1")!.id

model.send(.open(id: web))
until("log drawn in the window") { views(NSTextView.self).contains { $0.string.contains("GET / 200") } }
model.send(.log(action: .search(query: "GET")))
until("log search") { model.screen.log.matches > 0 && model.logs.target != nil }
model.send(.log(action: .search(query: "")))


@MainActor func logs() -> NSTextView? { views(NSTextView.self).first { $0.accessibilityLabel() == "Logs" } }
@MainActor func length() -> Int { logs()?.string.count ?? 0 }
@MainActor func top() -> CGFloat { logs()?.enclosingScrollView?.contentView.bounds.minY ?? 0 }
@MainActor func rest(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
let end = top()
logs()?.pageUp(nil)
until("Page Up pauses following") { model.screen.log.paused }
rest(0.5)
let paged = top()
rest(1.5)
if paged > end - 100 || top() != paged { print("FAILED the log moved under the reader: \(end) \(paged) \(top())"); exit(1) }
model.send(.log(action: .resume))
until("following again") { !model.screen.log.paused }
rest(0.3)
logs()?.setSelectedRange(NSRange(location: 0, length: 9))
rest(2.2)
if logs()?.selectedRange() != NSRange(location: 0, length: 9) { print("FAILED new lines took the selection: \(String(describing: logs()?.selectedRange()))"); exit(1) }
if !model.screen.log.held { print("FAILED no new line arrived"); exit(1) }
print("a selection survives new lines")
logs()?.setSelectedRange(NSRange(location: 0, length: 0))
model.send(.log(action: .resume))
model.send(.openTab(id: db, tab: .terminal))
until("shell opened") { terminalText().contains("#") }
rest(0.3)
press("echo live-$((6*7)) $(stty size)\n")
until("typed keys reach the shell and its answer is drawn") { terminalText().contains("live-42") }
model.send(.back)
model.send(.openTab(id: db, tab: .terminal))
until("the session survives leaving the tab") { terminalText().contains("live-42") }
press("exit 3\n")
until("the shell says how it ended") { model.screen.terminals.first { $0.id == db }?.note.contains("status 3") == true }
model.restartShell(of: db)
until("a new session starts clean") { terminalText().contains("#") && !terminalText().contains("live-42") }

model.send(.selectTab(tab: .files))
until("container files listed") { model.screen.files?.listed == true && model.entries.contains { $0.name == "etc" } }
model.send(.file(action: .open(path: "/etc/motd", link: false)))
until("file opened in the editor") { views(NSTextView.self).contains { $0.isEditable && !$0.string.isEmpty && $0.string == model.document } }
let editor = views(NSTextView.self).first { $0.isEditable && $0.string == model.document }!
editor.insertText("edited-", replacementRange: NSRange(location: 0, length: 0))
until("an edit reaches the core") { model.screen.files?.dirty == true }
model.send(.selectTab(tab: .logs))
until("the editor is gone") { !views(NSTextView.self).contains { $0.isEditable && $0.string.contains("edited-") } }
model.send(.selectTab(tab: .files))
until("edits survive switching tabs") { views(NSTextView.self).contains { $0.isEditable && $0.string.hasPrefix("edited-") } }
model.send(.file(action: .save(leave: false, force: false)))
until("the edit is saved in the container") { model.screen.files?.status == "Saved" }
model.send(.selectTab(tab: .info))
until("the editor is gone after saving") { !views(NSTextView.self).contains { $0.isEditable && $0.string.contains("edited-") } }
model.send(.selectTab(tab: .files))
until("saved text survives switching tabs") { views(NSTextView.self).contains { $0.isEditable && $0.string.hasPrefix("edited-") } }
model.send(.file(action: .close))
let read = model.screen.files?.document ?? 0
model.send(.file(action: .open(path: "/etc/motd", link: false)))
until("the saved file reads back") { (model.screen.files?.document ?? 0) > read && model.document.hasPrefix("edited-") }
model.send(.file(action: .close))
model.send(.file(action: .open(path: "/etc/alpine-release", link: false)))
until("a second file opens") { model.screen.files?.file == "alpine-release" && views(NSTextView.self).contains { $0.isEditable && $0.string == model.document } }
let second = views(NSTextView.self).first { $0.isEditable && $0.string == model.document }!
let release = second.string
second.undoManager?.undo()
window.undoManager?.undo()
rest(0.1)
if model.document != release || model.screen.files?.dirty == true { print("FAILED undo changed a file that was only opened"); exit(1) }
second.insertText("x", replacementRange: NSRange(location: 0, length: 0))
second.undoManager?.undo()
if second.string != release || model.screen.files?.dirty == true { print("FAILED typing cannot be undone"); exit(1) }
print("undo belongs to one file")

model.send(.selectTab(tab: .stats))
until("graphs measured") { model.screen.stats.graphs.first?.series.first?.measured == true }
model.send(.settings(action: .show(on: true)))
until("settings read") { model.screen.settings.limits != nil }
for section in Section.allCases { model.send(.show(section: section)) }
until("disk measured") { model.screen.disk.measured }
model.close()
print("ok")
