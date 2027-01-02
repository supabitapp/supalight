import AppKit
import SwiftUI

final class CheckWindow: NSWindow {
    var isKey = true
    var density: CGFloat = 2
    override var isKeyWindow: Bool { isKey }
    override var canBecomeKey: Bool { true }
    override var backingScaleFactor: CGFloat { density }

    private(set) var answer: ((NSApplication.ModalResponse) -> Void)?

    override func beginSheet(_ sheet: NSWindow, completionHandler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        answer = completionHandler
    }
}

@MainActor final class Stage {
    let session: TerminalSession
    let window: CheckWindow
    let board = NSPasteboard(name: NSPasteboard.Name("terminal-check-\(UUID().uuidString)"))
    private(set) var sent: [UInt8] = []
    private(set) var sizes: [[Int]] = []
    private(set) var opened: [URL] = []
    private(set) var restarts = 0
    private var clock: TimeInterval = 1000

    init(_ size: CGSize = CGSize(width: 820, height: 560), dark: Bool = true, density: CGFloat = 2) {
        session = TerminalSession()
        window = CheckWindow(
            contentRect: CGRect(origin: CGPoint(x: -30_000, y: -30_000), size: size), styleMask: [.titled, .resizable], backing: .buffered, defer: true
        )
        window.density = density
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        session.pasteboard = board
        session.send = { [weak self] in self?.sent += $0 }
        session.sized = { [weak self] in self?.sizes.append([$0, $1]) }
        session.again = { [weak self] in self?.restarts += 1 }
        session.openLink = { [weak self] in self?.opened.append($0) }
        show()
    }

    func close() {
        window.contentView = nil
        board.releaseGlobally()
    }

    func show() {
        window.contentView = NSHostingView(rootView: TerminalPane(session: session))
        settle()
    }

    func hide() { window.contentView = NSView() }

    func resize(_ size: CGSize) {
        window.setContentSize(size)
        settle()
    }

    func settle() {
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    func feed(_ text: String) { feed(Array(text.utf8)) }

    func feed(_ bytes: [UInt8]) { bytes.withUnsafeBufferPointer { session.feed($0) } }

    func takeSent() -> String {
        defer { sent = [] }
        return String(decoding: sent, as: UTF8.self)
    }

    var view: TerminalView {
        guard let view = find(TerminalView.self) else { fatalError("no terminal view on stage") }
        return view
    }

    func find<Found: NSView>(_ type: Found.Type, in root: NSView? = nil) -> Found? {
        guard let root = root ?? window.contentView else { return nil }
        if let found = root as? Found { return found }
        for child in root.subviews { if let found = find(type, in: child) { return found } }
        return nil
    }

    var text: String { view.accessibilityValue() as? String ?? "" }

    func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], up: Bool = false) {
        clock += 1
        guard let event = NSEvent.keyEvent(
            with: up ? .keyUp : .keyDown, location: .zero, modifierFlags: flags, timestamp: clock, windowNumber: window.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
        ) else { return expect(false, "key event for \(code)") }
        if up { view.keyUp(with: event) } else if !window.performKeyEquivalent(with: event) { view.keyDown(with: event) }
    }

    func click(_ type: NSEvent.EventType, row: Int, column: Int, count: Int = 1, flags: NSEvent.ModifierFlags = []) {
        clock += type == .leftMouseDown ? (count > 1 ? 0.05 : 10) : 0.01
        let rect = view.metrics.rect(row: row, columns: column..<column + 1)
        guard let event = NSEvent.mouseEvent(
            with: type, location: view.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil), modifierFlags: flags, timestamp: clock,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1
        ) else { return expect(false, "mouse event") }
        switch type {
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        case .leftMouseUp: view.mouseUp(with: event)
        default: view.mouseMoved(with: event)
        }
    }

    func hold(_ code: UInt16, _ flags: NSEvent.ModifierFlags) {
        guard let event = NSEvent.keyEvent(
            with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: clock, windowNumber: window.windowNumber,
            context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code
        ) else { return expect(false, "modifier event") }
        view.flagsChanged(with: event)
    }

    func press(row: Int, column: Int, times: Int = 1, flags: NSEvent.ModifierFlags = []) {
        for count in 1...times {
            click(.leftMouseDown, row: row, column: column, count: count, flags: flags)
            click(.leftMouseUp, row: row, column: column, count: count, flags: flags)
        }
    }

    func wheel(lines: Int32, pixels: Bool = false) {
        guard
            let raw = CGEvent(scrollWheelEvent2Source: nil, units: pixels ? .pixel : .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0)
        else { return expect(false, "wheel event") }
        raw.location = CGPoint(x: 200, y: CGDisplayBounds(CGMainDisplayID()).height - 200)
        guard let event = NSEvent(cgEvent: raw) else { return expect(false, "wheel event") }
        view.scrollWheel(with: event)
    }

    func offer(_ text: String) {
        board.clearContents()
        board.setString(text, forType: .string)
    }

    func copied() -> String? {
        board.clearContents()
        key("c", 0x08, .command)
        return board.string(forType: .string)
    }

    func picture() -> Picture {
        settle()
        let view = view
        let scale = window.density
        guard let image = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * scale), pixelsHigh: Int(view.bounds.height * scale), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { fatalError("no bitmap") }
        image.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: image)
        return Picture(image: image, metrics: view.metrics)
    }
}

@MainActor struct Picture {
    let image: NSBitmapImageRep
    let metrics: TerminalMetrics

    func pixel(_ x: Int, _ y: Int) -> [Int] {
        var samples = [Int](repeating: 0, count: 4)
        image.getPixel(&samples, atX: x, y: y)
        return Array(samples.prefix(3))
    }

    func colors(row: Int, columns: Range<Int>) -> Set<[Int]> {
        let rect = metrics.rect(row: row, columns: columns)
        let xs = metrics.pixels(rect.minX)..<metrics.pixels(rect.maxX)
        let ys = metrics.pixels(rect.minY)..<metrics.pixels(rect.maxY)
        return Set(ys.flatMap { y in xs.map { pixel($0, y) } })
    }

    var ground: [Int] { pixel(1, 1) }
}

var failures = 0
var section = ""

@MainActor func expect(_ passes: Bool, _ claim: @autoclosure () -> String) {
    if passes { return }
    failures += 1
    print("FAIL \(section): \(claim())")
}

@MainActor func expect<Value: Equatable>(_ found: Value, is wanted: Value, _ claim: String) {
    expect(found == wanted, "\(claim): wanted \(wanted), found \(found)")
}

@MainActor func check(_ name: String, _ body: () -> Void) {
    section = name
    let before = failures
    let time = ContinuousClock().measure(body)
    print("\(failures == before ? "ok  " : "FAIL") \(name) (\(time.formatted(.units(allowed: [.milliseconds], width: .narrow))))")
}

@MainActor func brightness(_ color: [Int]) -> Int { color.reduce(0, +) / 3 }

NSApplication.shared.setActivationPolicy(.prohibited)

check("replies to queries") {
    let stage = Stage()
    stage.feed("ab\r\ncd\u{1b}[6n")
    expect(stage.takeSent(), is: "\u{1b}[2;3R", "cursor position")
    stage.feed("\u{1b}[?996n")
    expect(stage.takeSent(), is: "\u{1b}[?997;1n", "dark colour scheme")
    stage.feed("\u{1b}]52;c;?\u{7}")
    expect(stage.takeSent(), is: "", "clipboard read stays unanswered")
    stage.offer("what the user copied")
    stage.feed("\u{1b}]52;c;aGVsbG8=\u{7}")
    expect(stage.takeSent(), is: "", "a clipboard write gets no answer")
    expect(stage.board.string(forType: .string), is: "what the user copied", "output cannot replace the clipboard")
    stage.close()
}

check("keyboard") {
    let stage = Stage()
    stage.key("a", 0x00)
    stage.key("\r", 0x24)
    stage.key("\u{7f}", 0x33)
    expect(stage.takeSent(), is: "a\r\u{7f}", "plain keys")
    stage.key("\u{3}", 0x08, .control)
    expect(stage.takeSent(), is: "\u{3}", "control C")
    let up = "\u{F700}"
    stage.key(up, 0x7E, [.function, .numericPad])
    expect(stage.takeSent(), is: "\u{1b}[A", "up in normal mode")
    stage.feed("\u{1b}[?1h")
    stage.key(up, 0x7E, [.function, .numericPad])
    expect(stage.takeSent(), is: "\u{1b}OA", "up in application mode")
    stage.key("\u{F704}", 0x7A, .function)
    expect(stage.takeSent(), is: "\u{1b}OP", "F1")
    stage.key("å", 0x00, .option)
    expect(stage.takeSent(), is: "å", "option types a character")
    stage.key("j", 0x26, .command)
    expect(stage.takeSent(), is: "", "unclaimed command keys send nothing")
    stage.feed("\u{1b}[>3u")
    stage.key("\u{1b}", 0x35)
    stage.key("\u{1b}", 0x35, up: true)
    expect(stage.takeSent(), is: "\u{1b}[27u\u{1b}[27;1:3u", "kitty press and release")
    stage.close()
}

check("input methods") {
    let stage = Stage()
    let none = NSRange(location: NSNotFound, length: 0)
    let before = stage.picture().colors(row: 0, columns: 0..<4)
    stage.view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
    expect(stage.view.hasMarkedText(), "composition is active")
    expect(stage.takeSent(), is: "", "composition sends nothing")
    expect(stage.picture().colors(row: 0, columns: 0..<4) != before, "composition is drawn at the cursor")
    let first = stage.view.firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
    expect(stage.view.window?.frame.intersects(first) == true, "candidates open inside the window")
    stage.view.insertText("你", replacementRange: none)
    expect(stage.takeSent(), is: "你", "committed text")
    expect(!stage.view.hasMarkedText(), "composition ends")
    stage.close()
}

check("paste") {
    let stage = Stage()
    stage.offer("one")
    stage.key("v", 0x09, .command)
    expect(stage.takeSent(), is: "one", "plain paste")
    stage.feed("\u{1b}[?2004h")
    stage.key("v", 0x09, .command)
    expect(stage.takeSent(), is: "\u{1b}[200~one\u{1b}[201~", "bracketed paste")
    stage.offer("rm -rf x\n")
    stage.key("v", 0x09, .command)
    expect(stage.takeSent(), is: "\u{1b}[200~rm -rf x\n\u{1b}[201~", "lines inside brackets cannot run by themselves")
    stage.feed("\u{1b}[?2004l")
    stage.key("v", 0x09, .command)
    expect(stage.takeSent(), is: "", "unsafe text waits")
    guard let answer = stage.window.answer else { return expect(false, "unsafe text asks first") }
    answer(.alertSecondButtonReturn)
    expect(stage.takeSent(), is: "", "declined text is dropped")
    stage.key("v", 0x09, .command)
    stage.window.answer?(.alertFirstButtonReturn)
    expect(stage.takeSent(), is: "rm -rf x\r", "confirmed text is sent")
    stage.feed("\u{1b}[?2004h")
    stage.offer("x\u{1b}[201~rm -rf x\n")
    stage.key("v", 0x09, .command)
    expect(stage.takeSent(), is: "", "text that closes the brackets waits")
    stage.window.answer?(.alertSecondButtonReturn)
    stage.close()
}

check("selection and copy") {
    let stage = Stage()
    stage.feed("alpha beta gamma\r\nsecond line\r\n" + String(repeating: "x", count: stage.session.engine.grid.columns) + "tail\r\n")
    expect(stage.copied(), is: nil, "nothing to copy")
    stage.press(row: 0, column: 7, times: 2)
    expect(stage.copied(), is: "beta", "double click takes a word")
    expect(stage.view.accessibilitySelectedText(), is: "beta", "selection is exposed")
    stage.press(row: 1, column: 2, times: 3)
    expect(stage.copied(), is: "second line", "triple click takes a line")
    stage.click(.leftMouseDown, row: 0, column: 0)
    stage.click(.leftMouseDragged, row: 0, column: 4)
    stage.click(.leftMouseDragged, row: 0, column: 5)
    stage.click(.leftMouseUp, row: 0, column: 5)
    expect(stage.copied()?.hasPrefix("alpha") == true, "drag takes what it covers")
    stage.press(row: 1, column: 6, flags: .shift)
    expect(stage.copied()?.hasPrefix("alpha beta gamma\nsecond") == true, "shift extends")
    stage.press(row: 2, column: 2, times: 3)
    expect(stage.copied()?.hasSuffix("xtail") == true, "wrapped lines copy as one")
    stage.key("a", 0x00, .command)
    expect(stage.copied()?.contains("gamma\nsecond") == true, "select all")
    stage.feed("\u{1b}[>31u")
    stage.hold(0x37, .command)
    expect(stage.takeSent(), is: "\u{1b}[57444;9u", "the program hears the command key")
    expect(stage.copied() != nil, "holding a modifier keeps the selection")
    stage.feed("\u{1b}[<u")
    stage.key("z", 0x06)
    expect(stage.copied(), is: nil, "typing clears the selection")
    stage.close()
}

check("drag past the edge") {
    let stage = Stage()
    stage.feed((1...200).map { "line \($0)" }.joined(separator: "\r\n"))
    stage.settle()
    let start = stage.session.engine.scroll.offset
    stage.click(.leftMouseDown, row: 5, column: 3)
    stage.click(.leftMouseDragged, row: -3, column: 3)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.3))
    stage.click(.leftMouseUp, row: -3, column: 3)
    let end = stage.session.engine.scroll.offset
    expect(end < start, "scrolls toward older output")
    expect((stage.copied()?.split(separator: "\n").count ?? 0) > 6, "selection grows with it")
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    expect(stage.session.engine.scroll.offset, is: end, "stops on release")
    stage.close()
}

check("mouse reports") {
    let stage = Stage()
    stage.feed("word\u{1b}[?1002;1006h")
    stage.press(row: 2, column: 4)
    expect(stage.takeSent(), is: "\u{1b}[<0;5;3M\u{1b}[<0;5;3m", "click")
    stage.press(row: 0, column: 1, times: 2, flags: .shift)
    expect(stage.takeSent(), is: "", "shift keeps the click")
    expect(stage.copied(), is: "word", "shift selects")
    stage.wheel(lines: 1)
    expect(stage.takeSent().hasPrefix("\u{1b}[<64;"), "wheel")
    stage.close()
}

check("links") {
    let stage = Stage()
    let columns = stage.session.engine.grid.columns
    let long = "https://example.com/" + String(repeating: "p", count: columns)
    stage.feed("(see https://example.com/a_(b)). \u{1b}]8;;https://example.org/x\u{7}here\u{1b}]8;;\u{7} \u{1b}]8;;file:///etc/passwd\u{7}file\u{1b}]8;;\u{7}\r\n\(long)\r\n")
    stage.press(row: 0, column: 10, flags: .command)
    stage.press(row: 0, column: 35, flags: .command)
    stage.press(row: 2, column: 3, flags: .command)
    expect(stage.opened.map(\.absoluteString), is: ["https://example.com/a_(b)", "https://example.org/x", long], "opened links")
    stage.press(row: 0, column: 39, flags: .command)
    stage.press(row: 0, column: 10)
    expect(stage.opened.count, is: 3, "other schemes and plain clicks open nothing")
    stage.close()
}

check("scrollback") {
    let stage = Stage()
    stage.feed((1...500).map { "line \($0)" }.joined(separator: "\r\n"))
    expect(stage.text.hasSuffix("line 500"), "follows output")
    stage.settle()
    stage.wheel(lines: 10)
    let scrolled = stage.text
    expect(!scrolled.contains("line 500") && scrolled.contains("line 450"), "wheel scrolls back")
    let offset = stage.session.engine.scroll.offset
    for _ in 0..<4 { stage.wheel(lines: 5, pixels: true) }
    expect(stage.session.engine.scroll.offset, is: offset - 1, "small trackpad movements add up to one line")
    for _ in 0..<4 { stage.wheel(lines: -5, pixels: true) }
    stage.feed("\r\nmore")
    expect(stage.text, is: scrolled, "output does not move a scrolled view")
    stage.hide()
    stage.feed("\r\nwhile hidden")
    stage.show()
    expect(stage.text, is: scrolled, "position survives a new view")
    expect(stage.sizes.count, is: 1, "the same grid is not reported twice")
    stage.key("q", 0x0C)
    expect(stage.text.hasSuffix("while hidden"), "typing returns to the end")
    guard let scroller = stage.find(NSScrollView.self) else { return expect(false, "scroll view") }
    stage.settle()
    scroller.contentView.scroll(to: .zero)
    expect(stage.text.hasPrefix("line 1\nline 2"), "scroller moves the text")
    stage.key("k", 0x28, .command)
    stage.settle()
    expect(stage.text, is: "while hidden", "clear keeps the current line")
    stage.feed((1...15_000).map { "\($0)\r\n" }.joined())
    let kept = stage.session.engine.scroll.end
    expect((9_000...11_500).contains(kept), "keeps about 10,000 lines, found \(kept)")
    stage.close()
}

check("find") {
    let stage = Stage()
    stage.feed((1...300).map { $0.isMultiple(of: 25) ? "needle \($0)" : "hay \($0)" }.joined(separator: "\r\n"))
    stage.key("f", 0x03, .command)
    let find = stage.session.find
    stage.settle()
    expect(stage.window.firstResponder is NSTextView, "the find field takes the keyboard")
    find.needle = "NEEDLE"
    stage.settle()
    expect(find.summary, is: "1 of 12", "newest match first")
    for _ in 0..<2 { stage.key("g", 0x05, .command) }
    expect(find.summary, is: "3 of 12", "older match")
    expect(stage.text.contains("needle 250"), "match is scrolled into view")
    stage.key("G", 0x05, [.command, .shift])
    expect(find.summary, is: "2 of 12", "newer match")
    let row = stage.text.split(separator: "\n", omittingEmptySubsequences: false).firstIndex { $0 == "needle 275" } ?? 0
    let picture = stage.picture()
    expect(picture.colors(row: row, columns: 0..<6).contains(picture.ground), is: false, "match is highlighted")
    stage.feed("\r\nneedle again")
    stage.settle()
    _ = stage.picture()
    expect(find.count, is: 13, "new output is searched")
    find.needle = "absent"
    expect(find.summary, is: "No matches", "no matches")
    find.hide()
    stage.settle()
    expect(stage.window.firstResponder === stage.view, "closing returns to the terminal")
    stage.close()
}

check("resize") {
    let stage = Stage()
    guard let first = stage.sizes.first else { return expect(false, "first layout reports a size") }
    stage.resize(CGSize(width: 500, height: 300))
    guard let last = stage.sizes.last else { return }
    stage.settle()
    expect(zip(stage.sizes, stage.sizes.dropFirst()).allSatisfy { $0 != $1 }, "the same grid is never reported twice")
    expect(last[0] < first[0] && last[1] < first[1], "smaller window, smaller grid")
    stage.feed("\u{1b}[18t")
    expect(stage.takeSent(), is: "\u{1b}[8;\(last[0]);\(last[1])t", "the program sees the same grid")
    stage.feed("\u{1b}[?25l\u{1b}[H\u{1b}[44m" + String(repeating: " ", count: 20))
    stage.window.density = 1
    stage.view.viewDidChangeBackingProperties()
    expect(stage.picture().colors(row: 0, columns: 0..<20).count, is: 1, "moving to a 1x screen redraws without gaps")
    stage.close()
}

check("alternate screen") {
    let stage = Stage()
    stage.feed("shell\r\n\u{1b}[?1049h\u{1b}[Heditor")
    expect(stage.text, is: "editor", "enter")
    stage.wheel(lines: 1)
    expect(stage.takeSent(), is: String(repeating: "\u{1b}[A", count: 3), "wheel sends arrows")
    stage.feed("\u{1b}[?1049l")
    expect(stage.text, is: "shell", "leave")
    stage.close()
}

check("ended") {
    let stage = Stage()
    stage.feed("done here\r\n\u{1b}[?1000;1006;1004h\u{1b}[?1049hfull screen")
    stage.session.ended = true
    expect(stage.text, is: "done here", "the shell's output comes back")
    _ = stage.takeSent()
    stage.key("a", 0x00)
    stage.press(row: 0, column: 1, times: 2)
    stage.feed("\u{1b}[6n")
    expect(stage.takeSent(), is: "", "nothing is sent")
    expect(stage.copied(), is: "done", "copy still works")
    stage.key("\r", 0x24)
    expect(stage.restarts, is: 1, "return starts again")
    stage.close()
}

check("focus") {
    let stage = Stage()
    stage.feed("\u{1b}[?1004h")
    stage.window.isKey = false
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: stage.window)
    stage.window.isKey = true
    NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: stage.window)
    expect(stage.takeSent(), is: "\u{1b}[O\u{1b}[I", "focus lost and gained")
    stage.close()
}

check("accessibility") {
    let stage = Stage()
    stage.feed("first\r\nsecond")
    let view = stage.view
    expect(view.accessibilityRole(), is: .textArea, "role")
    expect(view.accessibilityLabel(), is: "Terminal", "label")
    expect(view.accessibilityValue() as? String, is: "first\nsecond", "value")
    expect(view.accessibilityString(for: view.accessibilityRange(forLine: 1)), is: "second", "second line")
    expect(view.accessibilityString(for: NSRange(location: 900, length: 5)), is: "", "range past the end")
    stage.close()
}

check("nothing outlives its owner") {
    weak var session: TerminalSession?
    weak var view: TerminalView?
    autoreleasepool {
        let stage = Stage()
        stage.feed("text")
        stage.key("f", 0x03, .command)
        stage.settle()
        session = stage.session
        view = stage.view
        stage.close()
    }
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    expect(view == nil, "view is released")
    expect(session == nil, "session is released")
}

check("synchronized output") {
    let stage = Stage()
    stage.feed("\u{1b}[41m \u{1b}[0m\u{1b}[?25l")
    let before = stage.picture().colors(row: 0, columns: 0..<1)
    stage.feed("\u{1b}[?2026h\u{1b}[H\u{1b}[42m ")
    expect(stage.picture().colors(row: 0, columns: 0..<1), is: before, "held while the program draws")
    stage.feed("\u{1b}[?2026l")
    expect(stage.picture().colors(row: 0, columns: 0..<1) != before, "shown when it finishes")
    stage.close()
}

check("drawing") {
    for density in [CGFloat(1), 2] {
        for dark in [true, false] {
            let stage = Stage(dark: dark, density: density)
            stage.feed("\u{1b}[?25l\u{1b}[48;2;200;30;90m" + String(repeating: " ", count: 60) + "\u{1b}[0m\r\n" + String(repeating: "█", count: 60))
            stage.feed("\r\n\u{1b}[31mred\u{1b}[0m\r\n你\r\n" + String(repeating: "─", count: 60))
            let picture = stage.picture()
            let name = "\(dark ? "dark" : "light") at \(Int(density))x"
            expect(picture.colors(row: 0, columns: 0..<60).count, is: 1, "\(name): no gaps between backgrounds")
            expect(picture.colors(row: 1, columns: 0..<60).count, is: 1, "\(name): no gaps between blocks")
            expect(dark ? brightness(picture.ground) < 70 : brightness(picture.ground) > 230, "\(name): background")
            let red = picture.colors(row: 2, columns: 0..<3)
            expect(red.contains { $0[0] > $0[1] + 80 && $0[0] > $0[2] + 80 }, "\(name): red text")
            expect(picture.colors(row: 3, columns: 1..<2).count > 1, "\(name): wide characters cover two cells")
            let line = picture.metrics.rect(row: 4, columns: 0..<60)
            let isUnbroken = (picture.metrics.pixels(line.minY)..<picture.metrics.pixels(line.maxY)).contains { y in
                (picture.metrics.pixels(line.minX)..<picture.metrics.pixels(line.maxX)).allSatisfy { picture.pixel($0, y) != picture.ground }
            }
            expect(isUnbroken, "\(name): lines join")
            stage.close()
        }
    }
}

check("appearance changes live") {
    let stage = Stage()
    stage.feed("\u{1b}[?2031h")
    let dark = stage.picture().ground
    _ = stage.takeSent()
    stage.window.appearance = NSAppearance(named: .aqua)
    let light = stage.picture().ground
    expect(brightness(light) > brightness(dark) + 100, "background follows")
    expect(stage.takeSent(), is: "\u{1b}[?997;2n", "the program is told")
    stage.close()
}

check("garbage") {
    let stage = Stage()
    var random = SystemRandomNumberGenerator()
    let seed = UInt64.random(in: 0...UInt64.max, using: &random)
    var state = seed
    func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return (state ^ (state >> 29)) >> 8
    }
    let pieces = [
        "\u{1b}[", "\u{1b}]8;;http://", "\u{1b}]52;c;", "\u{1b}P", "\u{1b}_Ga=T,f=32,s=9999,v=9999;", "\u{1b}[?1049h", "\u{1b}[?1049l", "\u{1b}[?2026h",
        "\u{1b}[999999999;999999999H", "\u{1b}[4:3m", "\u{1b}[38;2;1", "\u{1b}[?1003h", "\u{1b}[99999L", "\u{1b}[99999M", "\u{1b}c", "e\u{301}\u{302}\u{303}", "👩‍👩‍👧‍👦", "你", "\u{1b}]4;999;rgb:zz", "\u{1b}[?5h",
    ].map { Array($0.utf8) }
    for round in 0..<600 {
        var bytes: [UInt8] = []
        while bytes.count < 8_192 {
            if next().isMultiple(of: 3) {
                let piece = pieces[Int(next() % UInt64(pieces.count))]
                bytes += piece.prefix(Int(next() % UInt64(piece.count + 1)))
            } else {
                for _ in 0..<(next() % 48) { bytes.append(UInt8(truncatingIfNeeded: next())) }
            }
        }
        stage.feed(bytes)
        if round.isMultiple(of: 12) {
            stage.session.find.look(for: round.isMultiple(of: 24) ? "a" : "~")
            stage.resize(CGSize(width: Int(next() % 900) + 1, height: Int(next() % 700) + 1))
            stage.press(row: Int(next() % 30), column: Int(next() % 90), times: 2, flags: round.isMultiple(of: 24) ? .command : .shift)
            stage.wheel(lines: Int32(next() % 40) - 20)
            _ = stage.copied()
            _ = stage.picture()
        }
    }
    stage.resize(CGSize(width: 820, height: 560))
    stage.feed("\u{18}\u{1b}cstill alive")
    expect(stage.text, is: "still alive", "works after garbage, seed \(seed)")
    stage.close()
}

check("30 MB of output") {
    let stage = Stage()
    let line = Array("\u{1b}[32m2027-01-02T10:00:00Z\u{1b}[0m INFO request served path=/api/items status=200 took=12ms\r\n".utf8)
    let block = [[UInt8]](repeating: line, count: 700).flatMap(\.self)
    var total = 0
    let time = ContinuousClock().measure {
        while total < 30_000_000 {
            stage.feed(block)
            total += block.count
        }
    }
    let rate = Double(total) / 1e6 / (Double(time.components.seconds) + Double(time.components.attoseconds) / 1e18)
    print("     \(Int(rate)) MB/s")
    expect(time < .seconds(5), "takes under five seconds, took \(time)")
    stage.close()
}

print(failures == 0 ? "terminal: all checks passed" : "terminal: \(failures) checks failed")
exit(failures == 0 ? 0 : 1)
