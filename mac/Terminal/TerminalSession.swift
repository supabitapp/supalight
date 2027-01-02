import AppKit
import GhosttyVt

@MainActor final class TerminalSession {
    private static let quietBetweenBells = Duration.milliseconds(200)

    var send: ([UInt8]) -> Void = { _ in }
    var sized: (_ rows: Int, _ cols: Int) -> Void = { _, _ in }
    var again: () -> Void = {}
    var ended = false {
        didSet {
            guard ended != oldValue else { return }
            engine.release()
            view?.sessionDidChange()
        }
    }

    var pasteboard = NSPasteboard.general
    var openLink: (URL) -> Void = { NSWorkspace.shared.open($0) }

    let engine: TerminalEngine
    let selector: TerminalSelector
    let find: TerminalFind
    weak var view: TerminalView?
    private let input: TerminalInput
    private var size: (rows: Int, columns: Int)?
    private var lastBell: ContinuousClock.Instant?

    init() {
        engine = TerminalEngine()
        selector = TerminalSelector(engine)
        input = TerminalInput(engine)
        find = TerminalFind(engine)
        find.changed = { [weak self] in self?.view?.contentDidChange() }
        find.closed = { [weak self] in self?.view?.takeFocus() }
    }

    func feed(_ bytes: UnsafeBufferPointer<UInt8>) {
        perform(engine.feed(bytes))
        view?.contentDidChange()
    }

    func resize(_ grid: TerminalGrid) {
        guard size == nil || grid != engine.grid else { return }
        let effects = engine.resize(grid)
        if size.map({ $0 != (grid.rows, grid.columns) }) ?? true {
            size = (grid.rows, grid.columns)
            sized(grid.rows, grid.columns)
        }
        perform(effects)
        view?.contentDidChange()
    }

    func apply(_ theme: TerminalTheme) {
        let isNew = engine.theme.map { $0.scheme != theme.scheme } ?? false
        engine.apply(theme)
        if isNew { transmit(input.colorScheme(theme.scheme)) }
        view?.contentDidChange()
    }

    func press(_ stroke: TerminalKeystroke) {
        let bytes = input.encode(stroke)
        guard !bytes.isEmpty, !ended else { return }
        if stroke.isTyping { returnToPrompt() }
        transmit(bytes)
    }

    func point(_ event: TerminalMouseInput, surface: GhosttyMouseEncoderSize) {
        transmit(input.encode(event, surface: surface))
    }

    func focus(_ isFocused: Bool) { transmit(input.focus(isFocused)) }

    func type(_ text: String) {
        if text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            paste(text)
        } else {
            press(TerminalKeystroke(text: text))
        }
    }

    func paste(_ text: String) {
        let text = text.replacing("\r\n", with: "\n")
        guard !text.isEmpty, !ended else { return }
        if input.isSafeToPaste(text) {
            insert(text)
        } else {
            view?.confirmPaste(text) { [weak self] in self?.insert(text) }
        }
    }

    func copySelection() {
        guard let text = engine.selectedText else { return }
        write(text)
    }

    func select(_ change: () -> Void) {
        change()
        view?.contentDidChange()
    }

    func clear() {
        engine.clear()
        view?.contentDidChange()
    }

    private func insert(_ text: String) {
        guard !ended else { return }
        returnToPrompt()
        transmit(input.paste(text))
    }

    private func returnToPrompt() {
        engine.selection = nil
        engine.scrollToEnd()
        view?.contentDidChange()
    }

    private func transmit(_ bytes: [UInt8]) {
        guard !bytes.isEmpty, !ended else { return }
        send(bytes)
    }

    private func perform(_ effects: TerminalEffects) {
        transmit(effects.replies)
        if let text = effects.clipboard { write(text) }
        if effects.bell { ring() }
    }

    private func write(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private func ring() {
        guard view?.isFocused == true else { return }
        if let lastBell, ContinuousClock.now - lastBell < Self.quietBetweenBells { return }
        lastBell = .now
        NSSound.beep()
    }
}
