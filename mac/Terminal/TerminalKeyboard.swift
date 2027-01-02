import AppKit
import GhosttyVt

struct TerminalKeyState {
    var pressed: Set<UInt16> = []
    var typed: [String]?
}

extension TerminalView {
    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) { return super.keyDown(with: event) }
        if session.ended { return review(event) }
        NSCursor.setHiddenUntilMouseMoves(true)
        let wasComposing = marked != nil
        keys.typed = []
        interpretKeyEvents([event])
        let typed = keys.typed ?? []
        keys.typed = nil
        keys.pressed.insert(event.keyCode)
        var stroke = event.keystroke(event.isARepeat ? GHOSTTY_KEY_ACTION_REPEAT : GHOSTTY_KEY_ACTION_PRESS)
        if typed.isEmpty {
            stroke.isComposing = wasComposing || marked != nil
            session.press(stroke)
        }
        for text in typed {
            if wasComposing {
                session.type(text)
            } else {
                stroke.text = text.isControl ? stroke.text : text
                session.press(stroke)
            }
        }
    }

    override func keyUp(with event: NSEvent) {
        guard keys.pressed.remove(event.keyCode) != nil else { return super.keyUp(with: event) }
        session.press(event.keystroke(GHOSTTY_KEY_ACTION_RELEASE))
    }

    override func flagsChanged(with event: NSEvent) {
        pointer.wantsLink = event.modifierFlags.contains(.command)
        updatePointer()
        guard marked == nil, let isDown = event.isModifierDown else { return }
        session.press(event.keystroke(isDown ? GHOSTTY_KEY_ACTION_PRESS : GHOSTTY_KEY_ACTION_RELEASE))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        let held = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let isTarget = window?.firstResponder === self
        if isTarget, held.contains(.control), !held.contains(.command) {
            keyDown(with: event)
            return true
        }
        guard held.contains(.command) else { return super.performKeyEquivalent(with: event) }
        let key = (event.characters(byApplyingModifiers: .command) ?? event.charactersIgnoringModifiers ?? "").lowercased()
        let isHandled = isTarget && edit(held, key) || (isTarget || session.find.isFocused) && find(held, key)
        return isHandled || super.performKeyEquivalent(with: event)
    }

    private func edit(_ held: NSEvent.ModifierFlags, _ key: String) -> Bool {
        switch (held, key) {
        case (.command, "c") where engine.selection != nil: copy(nil)
        case (.command, "v"): paste(nil)
        case (.command, "a"): selectAll(nil)
        case (.command, "k"): clearTerminal(nil)
        default: return false
        }
        return true
    }

    private func find(_ held: NSEvent.ModifierFlags, _ key: String) -> Bool {
        switch (held, key) {
        case (.command, "f"): session.find.show()
        case (.command, "g"): session.find.selectOlder()
        case ([.command, .shift], "g"): session.find.selectNewer()
        default: return false
        }
        return true
    }

    private func review(_ event: NSEvent) {
        switch event.terminalKey {
        case GHOSTTY_KEY_ENTER, GHOSTTY_KEY_NUMPAD_ENTER: if !event.isARepeat { session.again() }
        case GHOSTTY_KEY_PAGE_UP: session.select { engine.scroll(by: -engine.grid.rows) }
        case GHOSTTY_KEY_PAGE_DOWN: session.select { engine.scroll(by: engine.grid.rows) }
        case GHOSTTY_KEY_HOME: session.select { engine.scroll(toRow: 0) }
        case GHOSTTY_KEY_END: session.select { engine.scrollToEnd() }
        default: super.keyDown(with: event)
        }
    }
}

extension TerminalView: @preconcurrency NSTextInputClient {
    override func doCommand(by selector: Selector) {}

    func insertText(_ string: Any, replacementRange: NSRange) {
        marked = nil
        let text = Self.plain(string)
        guard !text.isEmpty else { return }
        if keys.typed != nil {
            keys.typed?.append(text)
        } else {
            session.type(text)
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard !session.ended else { return }
        marked = TerminalMarkedText(Self.plain(string), selection: selectedRange)
    }

    func unmarkText() {
        guard let text = marked?.text else { return }
        insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    func discardMarkedText() {
        guard marked != nil else { return }
        marked = nil
        inputContext?.discardMarkedText()
    }

    func hasMarkedText() -> Bool { marked != nil }

    func markedRange() -> NSRange {
        marked.map { NSRange(location: 0, length: ($0.text as NSString).length) } ?? NSRange(location: NSNotFound, length: 0)
    }

    func selectedRange() -> NSRange { marked?.selection ?? NSRange(location: 0, length: 0) }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard let text = marked?.text as NSString? else { return nil }
        let range = NSIntersectionRange(range, NSRange(location: 0, length: text.length))
        guard range.length > 0 else { return nil }
        actualRange?.pointee = range
        return NSAttributedString(string: text.substring(with: range))
    }

    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        var rect = markedRect ?? cursorRect
        if let marked {
            let length = (marked.text as NSString).length
            let index = range.location == NSNotFound ? length : min(max(0, range.location), length)
            let offset = CTLineGetOffsetForStringIndex(marked.line, index, nil)
            rect.origin.x += offset
            rect.size.width = max(0, rect.width - offset)
        }
        let inWindow = convert(rect, to: nil)
        return window?.convertToScreen(inWindow) ?? inWindow
    }

    private static func plain(_ string: Any) -> String {
        (string as? NSAttributedString)?.string ?? string as? String ?? ""
    }
}

extension String {
    var isControl: Bool {
        guard let first = unicodeScalars.first else { return true }
        return first.value < 0x20 || first.value == 0x7F || (0xF700...0xF8FF).contains(first.value)
    }
}

extension NSEvent.ModifierFlags {
    func isHeld(_ mask: Int32) -> Bool { rawValue & UInt(mask) != 0 }

    var terminalMods: GhosttyMods {
        var mods = 0
        if contains(.shift) { mods |= Int(GHOSTTY_MODS_SHIFT) }
        if contains(.control) { mods |= Int(GHOSTTY_MODS_CTRL) }
        if contains(.option) { mods |= Int(GHOSTTY_MODS_ALT) }
        if contains(.command) { mods |= Int(GHOSTTY_MODS_SUPER) }
        if contains(.capsLock) { mods |= Int(GHOSTTY_MODS_CAPS_LOCK) }
        if isHeld(NX_DEVICERSHIFTKEYMASK) { mods |= Int(GHOSTTY_MODS_SHIFT_SIDE) }
        if isHeld(NX_DEVICERCTLKEYMASK) { mods |= Int(GHOSTTY_MODS_CTRL_SIDE) }
        if isHeld(NX_DEVICERALTKEYMASK) { mods |= Int(GHOSTTY_MODS_ALT_SIDE) }
        if isHeld(NX_DEVICERCMDKEYMASK) { mods |= Int(GHOSTTY_MODS_SUPER_SIDE) }
        return GhosttyMods(mods)
    }
}

extension NSEvent {
    var terminalKey: GhosttyKey { TerminalKeymap.keys[keyCode] ?? GHOSTTY_KEY_UNIDENTIFIED }

    func keystroke(_ action: GhosttyKeyAction) -> TerminalKeystroke {
        var stroke = TerminalKeystroke(action: action, key: terminalKey, mods: modifierFlags.terminalMods)
        guard type != .flagsChanged else {
            stroke.isModifier = true
            return stroke
        }
        stroke.consumed = modifierFlags.subtracting([.control, .command]).terminalMods
        stroke.unshifted = characters(byApplyingModifiers: [])?.unicodeScalars.first?.value ?? 0
        let text = characters.map { $0.isControl ? characters(byApplyingModifiers: modifierFlags.subtracting(.control)) ?? "" : $0 } ?? ""
        stroke.text = text.isControl ? "" : text
        return stroke
    }

    var isModifierDown: Bool? {
        guard let key = TerminalKeymap.modifiers[keyCode] else { return nil }
        guard modifierFlags.contains(key.flag) else { return false }
        let isOwn = modifierFlags.isHeld(key.side)
        return isOwn || !modifierFlags.isHeld(key.otherSide)
    }
}
